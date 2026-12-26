"""授权记忆检索与整理。"""

from src.agent.memory import Memory, render_selected
from src.agent.memory.contracts import (
    MemoryAccess,
    MemoryBudget,
    MemoryCandidates,
    MemoryNodeRef,
    MemoryQuery,
    MemorySelectionContext,
    SelectedMemories,
)
from src.agent.skills.contracts import SkillInvocation


class MemoryRetrievalSkill:
    def __init__(self, *, memory: Memory) -> None:
        self._memory = memory

    async def search_memory(
        self, invocation: SkillInvocation, *, query: MemoryQuery, max_candidates: int | None, association: str
    ) -> MemoryCandidates:
        return await self._memory.search(
            MemoryAccess(invocation.character_id, invocation.user_id),
            query,
            max_candidates=max_candidates,
            association=association,
        )

    async def locate_citywalk(
        self, invocation: SkillInvocation, query: MemoryQuery, clue: str
    ) -> tuple[MemoryNodeRef, ...]:
        return await self._memory.locate_citywalk(
            MemoryAccess(invocation.character_id, invocation.user_id), query, clue
        )

    async def select_memory(
        self,
        invocation: SkillInvocation,
        candidates: tuple[MemoryCandidates, ...],
        context: MemorySelectionContext,
        budget: MemoryBudget,
    ) -> SelectedMemories:
        return await self._memory.select(
            MemoryAccess(invocation.character_id, invocation.user_id), candidates, context, budget
        )

    render_selected = staticmethod(render_selected)
