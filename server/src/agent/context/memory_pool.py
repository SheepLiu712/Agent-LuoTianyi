"""当前通话已召回的原始候选与容量截断信息。"""

from collections import OrderedDict
from dataclasses import dataclass
from typing import Literal

from src.agent.memory.contracts import MemoryCandidate, MemoryCandidates, MemoryNodeRef, SelectedMemories

from ._lifecycle import _Lifecycle


@dataclass(frozen=True, slots=True)
class CallMemory:
    candidate: MemoryCandidate
    source_truncated: bool
    truncation_reasons: tuple[Literal["node_limit", "token_limit"], ...]

    @property
    def content_ref(self) -> MemoryNodeRef:
        return self.candidate.materials[0].content_ref


class CallMemoryPool:
    def __init__(self, capacity: int = 10) -> None:
        if not 0 < capacity <= 10:
            raise ValueError("通话记忆池容量必须介于 1 和 10")
        self._state = _Lifecycle()
        self._capacity = capacity
        self._items: OrderedDict[MemoryNodeRef, CallMemory] = OrderedDict()

    def remember(self, memory: CallMemory) -> None:
        self._state.check()
        self._items.pop(memory.content_ref, None)
        self._items[memory.content_ref] = memory
        while len(self._items) > self._capacity:
            self._items.popitem(last=False)

    def snapshot(self) -> tuple[CallMemory, ...]:
        self._state.check()
        return tuple(self._items.values())

    def remember_selection(self, batch: MemoryCandidates, selected: SelectedMemories) -> None:
        self.discard_unavailable(selected)
        refs = {material.content_ref for unit in selected.items for material in unit.materials}
        for candidate in batch.items:
            ref = candidate.materials[0].content_ref
            if ref in refs:
                self.remember(CallMemory(candidate, batch.truncated, batch.truncation_reasons))
                refs.remove(ref)

    def discard_unavailable(self, selected: SelectedMemories) -> None:
        self._state.check()
        for excluded in selected.excluded:
            if excluded.reason in ("unavailable", "access_revoked"):
                self._items.pop(excluded.content_ref, None)

    def candidates(self) -> tuple[MemoryCandidates, ...]:
        return tuple(
            MemoryCandidates((item.candidate,), item.source_truncated, item.truncation_reasons)
            for item in self.snapshot()
        )

    def clear(self) -> None:
        self._state.check()
        self._items.clear()

    def _close(self) -> None:
        self._items.clear()
