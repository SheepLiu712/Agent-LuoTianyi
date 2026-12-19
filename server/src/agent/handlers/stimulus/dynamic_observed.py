"""动态观察事实的角色决策：是否回复，以及独立提交记忆。"""

from __future__ import annotations

from uuid import uuid4

import src.domain.agent as d
from src.agent.processing.plan_emitter import ActionPlanDraft, PlanEmitter
from src.agent.skills.expression.dynamic import DynamicGenerationError, DynamicSkill, DynamicTarget
from src.agent.skills.invocation import handling_invocation
from src.agent.skills.memory_write import MemoryWriteSkill
from src.domain.dynamic_access import DynamicSourceUnavailable
from src.utils.logger import get_logger


class DynamicObservedHandler:
    """读结构化线程决定回复或明确忽略，并独立写入记忆。

    记忆先于回复提交。生成回复失败后，已写入的记忆继续保留；
    「已存在角色回复」与「模型判断不回复」都经处理结算明确表达，不产生计划。
    """

    def __init__(
        self,
        character_id: str,
        reply: DynamicSkill,
        memory: MemoryWriteSkill,
    ) -> None:
        self._character_id = character_id
        self._reply = reply
        self._memory = memory
        self._logger = get_logger(__name__)

    async def handle(
        self,
        request: d.HandleStimulusRequest,
        plans: PlanEmitter,
    ) -> d.HandlingReport:
        """处理一次动态观察；回复不可用或决定忽略时都不冒充已回复。"""
        stimulus = request.stimulus
        if not isinstance(stimulus, d.DynamicObserved):
            raise TypeError("DynamicObservedHandler 只处理 DynamicObserved")
        invocation = handling_invocation(request, plans.context, user_id=stimulus.user_id)
        if stimulus.remember_target:
            await self._write_memory(invocation, stimulus)
        if not stimulus.consider_reply:
            return self._report(request, d.HandlingRequestStatus.COMPLETED, None, (stimulus.stimulus_id,))
        return await self._decide_reply(request, plans, stimulus, invocation)

    async def _write_memory(self, invocation, stimulus):
        try:
            await self._memory.write_dynamic(invocation, stimulus.target_kind.value, stimulus.target_message_id)
        except DynamicSourceUnavailable as error:
            self._logger.info("动态观察记忆暂不可读 target=%s reason=%s", stimulus.target_message_id, error)
        except Exception:
            if not stimulus.consider_reply:
                raise
            self._logger.exception("动态观察记忆待重试 target=%s", stimulus.target_message_id)

    async def _decide_reply(self, request, plans, stimulus, invocation):
        try:
            thread = await self._reply.read_thread(invocation, target=DynamicTarget(stimulus.dynamic_id))
        except DynamicSourceUnavailable:
            return self._report(request, d.HandlingRequestStatus.COMPLETED, None, (stimulus.stimulus_id,))
        if not any(message.message_id == stimulus.target_message_id for message in thread.messages):
            return self._report(request, d.HandlingRequestStatus.COMPLETED, None, (stimulus.stimulus_id,))
        try:
            decision = await self._reply.generate_reply(invocation, thread=thread, target_id=stimulus.target_message_id)
        except DynamicGenerationError:
            return self._report(request, d.HandlingRequestStatus.FAILED, d.HandlingErrorCode.DEPENDENCY_UNAVAILABLE, ())
        if decision.draft is None:
            self._logger.info("明确忽略动态互动 target=%s reason=%s", stimulus.target_message_id, decision.reason)
            return self._report(request, d.HandlingRequestStatus.COMPLETED, None, (stimulus.stimulus_id,))
        draft = decision.draft
        action = d.ReplyDynamic(
            action_id=str(uuid4()),
            body=draft.body,
            target=d.DynamicReplyTarget(dynamic_id=draft.dynamic_id, parent_comment_id=draft.parent_comment_id),
            owner_user_id=draft.owner_user_id,
        )
        receipt = await plans.emit(
            ActionPlanDraft(
                source_stimulus_ids=(stimulus.stimulus_id,),
                actions=(action,),
            )
        )
        return self._report(
            request, d.HandlingRequestStatus.COMPLETED, None, (stimulus.stimulus_id,), plans=(receipt.plan_id,)
        )

    @staticmethod
    def _report(
        request: d.HandleStimulusRequest,
        status: d.HandlingRequestStatus,
        error_code: d.HandlingErrorCode | None,
        consumed: tuple[str, ...],
        *,
        plans: tuple[str, ...] = (),
    ) -> d.HandlingReport:
        pending = tuple(item.stimulus_id for item in request.interaction.pending_stimuli)
        return d.HandlingReport(
            request_id=request.request_id,
            trigger_stimulus_id=request.stimulus.stimulus_id,
            basis_interaction_revision=request.interaction.interaction_revision,
            request_status=status,
            considered_pending_stimulus_ids=pending,
            consumed_pending_stimulus_ids=consumed,
            retained_pending_stimulus_ids=tuple(item for item in pending if item not in consumed),
            emitted_plan_ids=plans,
            error_code=error_code,
            retryable=False,
        )
