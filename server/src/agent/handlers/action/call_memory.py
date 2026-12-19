"""通话记忆工具的授权召回、候选整理与背景复核。"""

from datetime import datetime
from zoneinfo import ZoneInfo

import src.domain.agent as d
from src.agent.memory.contracts import MemoryBudget, MemoryQuery, MemorySelectionContext
from src.agent.skills.contracts import SkillInvocation
from src.agent.skills.invocation import execution_invocation
from src.domain.call.omni import MemoryLookupHit, MemoryLookupResult
from src.domain.model_call import ModelCall
from src.infrastructure.observability.retrieval_timing import retrieval_call_scope
from src.infrastructure.observability.stage_timing import stage_timing


class LookupCallMemoryHandler:
    def __init__(self, retrieval, *, max_candidates: int = 3, budget: MemoryBudget = MemoryBudget(10, 16000)):
        self._retrieval = retrieval
        self._max_candidates = max_candidates
        self._budget = budget

    async def _select(self, invocation, interaction, candidates, text):
        return await self._retrieval.select_memory(
            invocation,
            candidates,
            MemorySelectionContext(text, (), (), interaction.user.read().profile.description),
            self._budget,
        )

    async def reverify(self, interaction) -> list[str]:
        pool = interaction.call_memory
        candidates = pool.candidates()
        if not candidates:
            return []
        identity = interaction.identity
        invocation = SkillInvocation(
            identity.character_id, ModelCall.task(identity.user_id), identity.interaction_id, d.CancellationToken()
        )
        selected = await self._select(invocation, interaction, candidates, "本次通话已召回的背景资料")
        pool.discard_unavailable(selected)
        return self._retrieval.render_selected(selected)

    async def realize(self, action, context, outputs):
        interaction = context.interaction_context
        if not isinstance(action, d.LookupCallMemory) or interaction is None:
            raise ValueError("memory lookup requires call context")
        identity = interaction.identity
        invocation = execution_invocation(identity.character_id, context, user_id=identity.user_id)
        timezone = ZoneInfo("Asia/Shanghai")
        query = MemoryQuery(action.query, datetime.now(timezone), timezone.key, ("public", "character", "user"))
        with retrieval_call_scope(
            context.interaction_id, action.turn_seq, response_id=action.response_id, tool_call_id=action.tool_call_id
        ):
            with stage_timing(f"call:{context.interaction_id}:{action.turn_seq}", "call.v2.retrieval"):
                batch = await self._retrieval.search_memory(
                    invocation, query=query, max_candidates=self._max_candidates, association="context"
                )
                selected = await self._select(invocation, interaction, (batch,), action.query)
        if context.cancellation.is_cancelled:
            raise d.SinkRejectedError("cancelled lookup", code=d.SinkRejectionCode.STALE_INTERACTION)
        interaction.call_memory.remember_selection(batch, selected)
        return d.ActionResult(
            action_id=action.action_id,
            status=d.ActionExecutionStatus.COMPLETED,
            error_code=None,
            irreversible_effect_committed=False,
            effect_ref=None,
            value=MemoryLookupResult(
                _hits(selected),
                source_truncated=selected.source_truncated,
                budget_omitted=any(item.reason == "budget" for item in selected.excluded),
            ),
        )


def _hits(selected) -> tuple[MemoryLookupHit, ...]:
    texts = {}
    for unit in selected.items:
        for material in unit.materials:
            texts.setdefault(material.content_ref, []).append(material.text)
    return tuple(MemoryLookupHit(ref.node_id, "\n".join(lines)) for ref, lines in texts.items())
