"""所有角色共享的回复生成技能；每次调用独立解析并输出草稿流。"""

import asyncio
import json
from collections.abc import AsyncIterator, Callable, Mapping
from dataclasses import asdict, dataclass
from typing import Literal

from src.agent.context.models import UserContextSnapshot
from src.agent.skills.contracts import (
    CharacterNarrative,
    ReplyDraft,
    SingingCatalogDisplay,
    SingingCue,
    SingingResolution,
)
from src.domain.model_call import ModelCall
from src.domain.preferences import address_instruction
from src.infrastructure.config.skills import SkillsConfig
from src.infrastructure.observability.reply_metrics import mark_chat_generation
from src.utils.logger import get_logger

from ._reply_resources import ReplyResources
from ._streaming_reply_parser import StreamingReplyParser


class ReplyPromptCapacityError(ValueError):
    """完整回复提示超过配置允许的容量。"""


@dataclass(frozen=True)
class ReplyPromptCapacity:
    measured: int
    effective_limit: int
    headroom: int
    model_context_window: int
    output_reserve: int


def measure_reply_prompt_capacity(resource: ReplyResources, prompt: dict, count_tokens) -> ReplyPromptCapacity:
    """渲染并计量发送给模型的完整提示，同时计入实际生效的输出预留。"""
    rendered = resource.llm.prompt_template.render(**prompt)
    return _measure_rendered(resource, rendered, count_tokens)


def _measure_rendered(resource, rendered, count_tokens):
    config = resource.config
    if isinstance(rendered, str):
        measured = count_tokens(rendered)
    else:
        # 分词器仅接收文本，按角色与正文计量，另为每段边界及回复起始标记预留空间。
        measured = 8 + sum(count_tokens(m["role"]) + count_tokens(m["content"]) + 8 for m in rendered)
    window = config.get("model_context_window", 128_000)
    params = getattr(resource.llm, "params", {})
    reserve = max(
        config.get("reply_output_reserve", 8192),
        params.get("max_tokens") or 0,
        params.get("max_completion_tokens") or 0,
    )
    limit = min(config.get("reply_prompt_limit", window), window - reserve)
    return ReplyPromptCapacity(measured, limit, limit - measured, window, reserve)


class ReplySkill:
    """按角色标识选择已绑定资源，不持有当前交互或写入聊天记录。"""

    def __init__(
        self, config: dict, *, llm_service, characters: Mapping, count_tokens: Callable[[str], int] = len
    ) -> None:
        if not characters:
            raise ValueError("回复技能至少需要一个角色的生成资源")
        self._resources = {}
        self._count_tokens = count_tokens
        for character_id, profile in characters.items():
            character_config = {**config, **config.get("characters", {}).get(character_id, {})}
            selected = SkillsConfig.resolve_reply_profile(character_config)
            module_config = selected["llm_module"]
            get_logger(__name__).info(
                "Reply character=%s profile=%s model=%s prompt=%s",
                character_id,
                character_config.get("active_profile", "legacy"),
                module_config["llm"]["name"],
                module_config.get("prompt_name"),
            )
            module = llm_service.register_llm_module(
                f"skill.reply.generate.{character_id}",
                {**module_config, "llm": {**module_config["llm"], "stream": True, "use_json": False}},
                stream=True,
            )
            self._resources[character_id] = ReplyResources(selected, module, profile)

    def narratives(self) -> dict[str, CharacterNarrative]:
        """提供已校验的人设资料，供其他内容生成能力共享。"""
        return {
            key: CharacterNarrative(
                name=value.character_name, persona=value.character_persona, speaking_style=value.speaking_style
            )
            for key, value in self._resources.items()
        }

    def expression_for_tone(self, character_id: str, tone: str) -> tuple[str, str]:
        """复用角色语气映射，返回表情及语音合成语气，不生成回复。"""
        return self._resources[character_id]._get_expressions_and_tts_tone(tone)

    def measure_prompt_capacity(
        self,
        character_id: str,
        *,
        reply_topic: str,
        user_context: UserContextSnapshot,
        conversation_history: str,
        current_time: str,
        proactive: bool = False,
        memory_hits: list[str] | None = None,
        singing_context: tuple[SingingCatalogDisplay, ...] | None = None,
    ) -> ReplyPromptCapacity:
        """用生产聊天模板计量固定输入，可保留超限后的负余量。"""
        resource = self._resources[character_id]
        prompt = self._prompt(
            resource,
            "chat",
            user_context,
            reply_topic,
            conversation_history,
            None,
            memory_hits,
            singing_context,
            current_time=current_time,
            proactive=proactive,
        )
        return measure_reply_prompt_capacity(resource, prompt, self._count_tokens)

    async def generate(
        self,
        character_id: str,
        *,
        call: ModelCall,
        reply_topic: str,
        scene: Literal["chat", "call"] = "chat",
        proactive: bool = False,
        user_context: UserContextSnapshot,
        conversation_history: str = "",
        fact_hits: list[str] | None = None,
        memory_hits: list[str] | None = None,
        singing_context: tuple[SingingCatalogDisplay, ...] | SingingResolution | None = None,
    ) -> AsyncIterator[ReplyDraft | SingingCue]:
        """输出已完成解析的草稿；调用方提前结束消费时必须关闭此异步流。"""
        if scene not in ("chat", "call"):
            raise ValueError(f"未知回复场景: {scene}")
        resource = self._resources[character_id]
        prompt = self._prompt(
            resource,
            scene,
            user_context,
            reply_topic,
            conversation_history,
            fact_hits,
            memory_hits,
            singing_context,
            proactive=proactive,
        )
        rendered = resource.llm.prompt_template.render(**prompt)
        self._check_capacity(character_id, resource, rendered)
        queue: asyncio.Queue[ReplyDraft | SingingCue] = asyncio.Queue(maxsize=1)
        available = asyncio.Event()

        async def emit(draft):
            mark_chat_generation("generated")
            await queue.put(draft)
            available.set()

        async def produce():
            try:
                segment = singing_context.segment if isinstance(singing_context, SingingResolution) else None
                await self._generate(resource, prompt, rendered, emit, segment, call=call)
            except Exception as error:
                get_logger(__name__).error(
                    "回复生成失败 character_id=%s error_type=%s", character_id, type(error).__name__
                )
                raise

        task = asyncio.create_task(produce())
        task.add_done_callback(lambda _: available.set())
        try:
            while True:
                await available.wait()
                available.clear()
                while not queue.empty():
                    yield queue.get_nowait()
                if task.done():
                    await task
                    break
        finally:
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)

    @staticmethod
    def _singing_context(context) -> str:
        if context is None:
            return ""
        if isinstance(context, SingingResolution):
            if context.kind == "sing":
                data = {"resolution": {"kind": "sing", "title": context.segment.title}}
            else:
                data = {"resolution": asdict(context)}
        else:
            data = {"capability_catalog": [asdict(item) for item in context]}
        return json.dumps(data, ensure_ascii=False, separators=(",", ":"))

    @staticmethod
    def _prompt(
        resource, scene, user, topic, history, facts, memories, singing_context, *, current_time=None, proactive=False
    ):
        prompt = asdict(
            resource.prompt_assembler.build(
                scene=scene,
                character_name=resource.character_name,
                character_persona=resource.character_persona,
                speaking_style=resource.speaking_style,
                reply_topic=topic,
                user_nickname="你",
                user_description=user.profile.description,
                preference_context=resource._build_preference_context(user),
                conversation_history=history,
                fact_hits=facts,
                memory_hits=memories,
                singing_context=ReplySkill._singing_context(singing_context),
                current_time=current_time,
            )
        )

        prompt["address_instruction"] = address_instruction(user.preferences.address)
        prompt["proactive"] = proactive
        prompt["singing_required"] = isinstance(singing_context, SingingResolution) and singing_context.kind == "sing"
        return prompt

    def _check_capacity(self, character_id, resource, prompt):
        capacity = _measure_rendered(resource, prompt, self._count_tokens)
        if capacity.headroom < 0:
            model = resource.llm.llm_client.get_interface_info().get("model")
            message = (
                f"回复提示超限 character={character_id} model={model} "
                f"measured={capacity.measured} limit={capacity.effective_limit} "
                f"output_reserve={capacity.output_reserve}"
            )
            get_logger(__name__).error(message)
            raise ReplyPromptCapacityError(message)

    @staticmethod
    async def _generate(resource, prompt, rendered, emit, segment, *, call: ModelCall):
        mark_chat_generation("started")
        parser = StreamingReplyParser(resource.response_parser, segment=segment)

        async def delta(text):
            for draft in parser.feed(text):
                await emit(draft)

        if isinstance(rendered, list):
            await resource.llm.generate_rendered(rendered, call=call, on_delta=delta)
        elif getattr(resource.llm, "stream", False):
            await resource.llm.generate_response(call=call, on_delta=delta, **prompt)
        else:
            await delta(await resource._call_llm(call=call, **prompt))
        for draft in parser.finish():
            await emit(draft)
