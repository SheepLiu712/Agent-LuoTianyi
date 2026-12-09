"""所有角色共享的回复生成技能；每次调用独立解析并输出草稿流。"""

import asyncio
import json
from collections.abc import AsyncIterator, Callable, Mapping
from dataclasses import asdict
from typing import Literal

from src.agent.context.models import UserContextSnapshot
from src.agent.skills.contracts import CharacterNarrative, ReplyDraft, ReplySingingDecision, SingingResourceCandidate
from src.infrastructure.config.skills import SkillsConfig
from src.infrastructure.observability.reply_metrics import mark_chat_generation
from src.utils.logger import get_logger

from ._reply_resources import ReplyResources
from ._streaming_reply_parser import StreamingReplyParser


class ReplyPromptCapacityError(ValueError):
    """完整回复提示超过配置允许的容量。"""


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
            module_config = SkillsConfig.require_model(character_config, f"agent_runtime.skills.reply.{character_id}")
            module = llm_service.register_llm_module(
                f"skill.reply.generate.{character_id}",
                module_config,
                stream=True,
            )
            self._resources[character_id] = ReplyResources(character_config, module, profile)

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

    async def generate(
        self,
        character_id: str,
        *,
        reply_topic: str,
        scene: Literal["chat", "call"] = "chat",
        user_context: UserContextSnapshot,
        conversation_history: str = "",
        fact_hits: list[str] | None = None,
        memory_hits: list[str] | None = None,
        singing_candidates: tuple[SingingResourceCandidate, ...] | None = None,
    ) -> AsyncIterator[ReplyDraft]:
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
            self._singing_context(False, singing_candidates, ()),
            wants_singing=False,
        )
        if singing_candidates is not None:
            self._check_capacity(character_id, resource, prompt, singing_candidates)
        queue: asyncio.Queue[ReplyDraft] = asyncio.Queue(maxsize=1)
        available = asyncio.Event()

        async def emit(draft):
            mark_chat_generation("generated")
            await queue.put(draft)
            available.set()

        async def produce():
            try:
                await self._generate(resource, prompt, emit)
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

    async def generate_singing(
        self,
        character_id: str,
        *,
        reply_topic: str,
        user_context: UserContextSnapshot,
        conversation_history: str,
        memory_hits: list[str],
        singing_candidates: tuple[SingingResourceCandidate, ...],
        recent_sung_segments: tuple[tuple[str, str], ...],
    ) -> tuple[tuple[ReplyDraft, ...], ReplySingingDecision]:
        resource = self._resources[character_id]
        prompt = self._prompt(
            resource,
            "chat",
            user_context,
            reply_topic,
            conversation_history,
            None,
            memory_hits,
            self._singing_context(True, singing_candidates, recent_sung_segments),
            wants_singing=True,
        )
        self._check_capacity(character_id, resource, prompt, singing_candidates)
        mark_chat_generation("started")
        response = await resource.llm.generate_response(**prompt)
        result = resource.response_parser.parse_singing(response)
        for _ in result[0]:
            mark_chat_generation("generated")
        return result

    @staticmethod
    def _singing_context(wants_singing, candidates, recent_segments) -> str:
        if candidates is None:
            return ""
        context = {"wants_singing": wants_singing, "singing_candidates": [asdict(item) for item in candidates]}
        if wants_singing:
            context["recent_sung_segments"] = recent_segments
        return json.dumps(context, ensure_ascii=False, separators=(",", ":"))

    @staticmethod
    def _prompt(resource, scene, user, topic, history, facts, memories, singing_context, *, wants_singing):
        return asdict(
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
                singing_context=singing_context,
                wants_singing=wants_singing,
            )
        )

    def _check_capacity(self, character_id, resource, prompt, candidates):
        config = resource.config
        measured = self._count_tokens(resource.llm.prompt_template.render(**prompt))
        window = config.get("model_context_window", 128_000)
        reserved = config.get("reply_output_reserve", 8192)
        params = getattr(resource.llm, "params", {})
        reserved = max(reserved, params.get("max_tokens") or 0, params.get("max_completion_tokens") or 0)
        limit = min(config.get("reply_prompt_limit", window), window - reserved)
        if measured > limit:
            model = resource.llm.llm_client.get_interface_info().get("model")
            message = (
                f"回复提示超限 character={character_id} model={model} songs={len(candidates)} "
                f"segments={sum(len(item.segment_ids) for item in candidates)} "
                f"measured={measured} limit={limit} output_reserve={reserved}"
            )
            get_logger(__name__).error(message)
            raise ReplyPromptCapacityError(message)

    @staticmethod
    async def _generate(resource, prompt, emit):
        mark_chat_generation("started")
        parser = StreamingReplyParser(resource.response_parser)

        async def delta(text):
            for draft in parser.feed(text):
                await emit(draft)

        if getattr(resource.llm, "stream", False):
            await resource.llm.generate_response(on_delta=delta, **prompt)
        else:
            await delta(await resource._call_llm(**prompt))
        for draft in parser.finish():
            await emit(draft)
