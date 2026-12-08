"""歌曲知识候选的受控处理入口：只做接纳，不产生外部效果。"""

from __future__ import annotations

import src.domain.agent as d
from src.agent.processing.plan_emitter import PlanEmitter
from src.agent.skills.invocation import handling_invocation
from src.agent.skills.memory_write import MemoryWriteSkill


class SongKnowledgeHandler:
    """将已校验的采集材料提交给统一记忆写入。"""

    def __init__(self, writer: MemoryWriteSkill) -> None:
        self._writer = writer

    async def handle(self, request: d.HandleStimulusRequest, plans: PlanEmitter) -> d.HandlingReport:
        stimulus = request.stimulus
        if not isinstance(stimulus, d.SongKnowledgeDiscovered):
            raise TypeError("SongKnowledgeHandler 只处理歌曲知识候选")
        await self._writer.write_song(handling_invocation(request, plans.context), stimulus)
        pending = tuple(item.stimulus_id for item in request.interaction.pending_stimuli)
        return d.HandlingReport(
            request_id=request.request_id,
            trigger_stimulus_id=stimulus.stimulus_id,
            basis_interaction_revision=request.interaction.interaction_revision,
            request_status=d.HandlingRequestStatus.COMPLETED,
            considered_pending_stimulus_ids=pending,
            consumed_pending_stimulus_ids=(stimulus.stimulus_id,),
            retained_pending_stimulus_ids=tuple(item for item in pending if item != stimulus.stimulus_id),
            emitted_plan_ids=(),
            error_code=None,
            retryable=False,
        )


__all__ = ["SongKnowledgeHandler"]
