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
    ) -> SingingResolution:
        catalog = self._singing.catalog(invocation)
        titles = {song.song_id: song.title for song in catalog}
        prompt = {
            "planning_context": json.dumps(
                {
                    "current_user_input": reply_topic,
                    "recent_context": conversation_history,
                    "selected_memories": memory_hits,
                    "catalog": [asdict(song) for song in catalog],
                    "recent_song_titles": [titles.get(song_id, song_id) for song_id, _ in recent_sung_segments],
                },
                ensure_ascii=False,
                separators=(",", ":"),
            )
        }
        measured = self._count_tokens(self._module.prompt_template.render(**prompt))
        if measured > self._limit:
            message = (
                f"选歌规划提示超限 character={invocation.character_id} songs={len(catalog)} "
                f"measured={measured} limit={self._limit}"
            )
            get_logger(__name__).error(message)
            raise ValueError(message)
        response = await self._module.generate_response(**prompt)
        try:
            decision = SingingPlannerDecision.parse(response)
            return await self._resolve(invocation, decision, titles, recent_sung_segments)
        except (TypeError, ValueError, EmptySongAudioError) as error:
            get_logger(__name__).error(
                "选歌规划结果校验失败 character=%s error_type=%s reason=%s",
                invocation.character_id,
                type(error).__name__,
                error,
            )
            raise

    async def _resolve(self, invocation, decision, titles, recent_sung_segments) -> SingingResolution:
        if decision.kind == "sing":
            if decision.song_id not in titles:
                raise ValueError("选歌规划引用了本轮目录之外的歌曲标识")
            segment = await self._singing.prepare_segment(invocation, decision.song_id, recent_sung_segments)
            return SingingResolution(kind="sing", segment=segment)
        if decision.kind == "request_learning":
            return self._singing.resolve_learning(invocation, decision.song_name, snapshot_titles=titles)
        if decision.kind == "clarify":
            return self._singing.clarify(invocation, decision.song_name)
        return SingingResolution(kind=decision.kind)
