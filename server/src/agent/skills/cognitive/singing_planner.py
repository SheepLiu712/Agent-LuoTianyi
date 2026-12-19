"""通过独立模型决定歌曲，由演唱服务校验并准备可执行结果。"""

import json
from collections.abc import Callable
from dataclasses import asdict

from src.agent.skills.contracts import SingingPlannerDecision, SingingResolution, SkillInvocation
from src.agent.skills.expression.singing import EmptySongAudioError, SingingSkill
from src.infrastructure.config.skills import SkillsConfig
from src.utils.logger import get_logger


class SingingPlanner:
    def __init__(self, config: dict, *, llm_service, singing: SingingSkill, count_tokens: Callable[[str], int] = len):
        self._singing = singing
        self._count_tokens = count_tokens
        module_config = SkillsConfig.require_singing_selection(config)
        self._module = llm_service.register_llm_module("skill.singing_selection", module_config)
        params = self._module.params
        reserve = max(config["output_reserve"], params.get("max_tokens") or 0, params.get("max_completion_tokens") or 0)
        self._limit = config["model_context_window"] - reserve

    async def plan(
        self,
        invocation: SkillInvocation,
        *,
        reply_topic: str,
        conversation_history: str,
        memory_hits: list[str],
        recent_sung_segments: tuple[tuple[str, str], ...],
        single_attempt: bool = False,
    ) -> SingingResolution:
        """单次测评保留首个结果及其错误，线上聊天允许纠错并保留文字回复。"""
        catalog = self._singing.catalog(invocation)
        titles = {song.song_id: song.title for song in catalog}
        context = {
            "current_user_input": reply_topic,
            "recent_context": conversation_history,
            "selected_memories": memory_hits,
            "catalog": [asdict(song) for song in catalog],
            "recent_song_titles": [titles.get(song_id, song_id) for song_id, _ in recent_sung_segments],
        }
        logger = get_logger(__name__)
        for attempt in (1, 2):
            if invocation.cancellation.is_cancelled:
                return SingingResolution(kind="no_sing")
            response = await self._request(invocation, context, attempt)
            if response is None and attempt == 2:
                break
            if invocation.cancellation.is_cancelled:
                return SingingResolution(kind="no_sing")
            try:
                decision = self._parse_selection(response, titles, invocation.character_id, attempt, single_attempt)
                if decision is None:
                    context["validation_error"] = (
                        "上次 song_id 不在本轮目录。请重新选择，逐字复制 catalog 中的 song_id。"
                    )
                    continue
                return await self._resolve(invocation, decision, titles, recent_sung_segments)
            except EmptySongAudioError as error:
                logger.warning("演唱资源失效 character=%s reason=%s", invocation.character_id, error)
                if single_attempt:
                    raise
                break
            except (TypeError, ValueError) as error:
                logger.error(
                    "选歌规划结果校验失败 character=%s attempt=%d error_type=%s reason=%s",
                    invocation.character_id,
                    attempt,
                    type(error).__name__,
                    error,
                )
                if attempt == 1:
                    raise
                break
        return SingingResolution(kind="singing_unavailable")

    @staticmethod
    def _parse_selection(response, titles, character_id, attempt, single_attempt) -> SingingPlannerDecision | None:
        decision = SingingPlannerDecision.parse(response)
        if decision.kind != "sing" or decision.song_id in titles:
            return decision
        get_logger(__name__).warning(
            "选歌标识不在目录 character=%s attempt=%d song_id=%r catalog_size=%d",
            character_id,
            attempt,
            decision.song_id,
            len(titles),
        )
        if single_attempt:
            raise ValueError("选歌规划引用了本轮目录之外的歌曲标识")
        return None

    async def _request(self, invocation: SkillInvocation, context: dict, attempt: int) -> str | None:
        """每次按完整提示检查容量。首次请求失败上报，纠错请求失败则停止选歌。"""
        prompt = {"planning_context": json.dumps(context, ensure_ascii=False, separators=(",", ":"))}
        measured = self._count_tokens(self._module.prompt_template.render(**prompt))
        if measured > self._limit:
            message = (
                f"选歌规划提示超限 character={invocation.character_id} songs={len(context['catalog'])} "
                f"measured={measured} limit={self._limit}"
            )
            get_logger(__name__).error(message)
            if attempt == 1:
                raise ValueError(message)
            return None
        if attempt == 1:
            return await self._module.generate_response(call=invocation.model_call, **prompt)
        try:
            return await self._module.generate_response(call=invocation.model_call, **prompt)
        except Exception as error:
            get_logger(__name__).error(
                "重新选歌请求失败 character=%s error_type=%s", invocation.character_id, type(error).__name__
            )
            return None

    async def _resolve(self, invocation, decision, titles, recent_sung_segments) -> SingingResolution:
        if decision.kind == "sing":
            segment = await self._singing.prepare_segment(invocation, decision.song_id, recent_sung_segments)
            return SingingResolution(kind="sing", segment=segment)
        if decision.kind == "request_learning":
            return self._singing.resolve_learning(invocation, decision.song_name, snapshot_titles=titles)
        if decision.kind == "clarify":
            return self._singing.clarify(invocation, decision.song_name)
        return SingingResolution(kind=decision.kind)
