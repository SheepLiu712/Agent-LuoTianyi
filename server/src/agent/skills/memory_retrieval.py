"""授权记忆检索与整理。"""

import json
from dataclasses import asdict

from src.agent.memory import Memory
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

    @staticmethod
    def render_selected(selected: SelectedMemories) -> list[str]:
        lines = []
        if selected.source_truncated:
            lines.append("本次记忆召回有截断或缺项，仅提供可用片段；不要声称内容完整或据此断定没有相关记忆。")
        if any(item.reason == "budget" for item in selected.excluded):
            lines.append("回复记忆预算省略了部分相关材料。请勿据此断定没有相关记忆或宣称材料完整。")
        if selected.items:
            lines.append(
                json.dumps(
                    {"items": [asdict(item) for item in selected.items], "source_truncated": selected.source_truncated},
                    ensure_ascii=False,
                    separators=(",", ":"),
                    default=lambda value: value.isoformat(),
                )
            )
        return lines
