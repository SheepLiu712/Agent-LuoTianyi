import pytest
from support.call_memory import candidate, pooled

from src.agent.context.memory_pool import CallMemoryPool
from src.agent.memory.contracts import MemoryCandidates, SelectedMemories, SelectedMemory


def test_call_pool_caps_content_nodes_at_ten():
    pool = CallMemoryPool()
    for index in range(12):
        pool.remember(pooled(str(index), f"memory-{index}"))
    assert [item.content_ref.node_id for item in pool.snapshot()] == [str(i) for i in range(2, 12)]
    with pytest.raises(ValueError):
        CallMemoryPool(11)


def test_call_pool_uses_stable_content_ref_for_lru_updates():
    pool = CallMemoryPool(3)
    for content_id, text in (("a", "old"), ("b", "second"), ("c", "third"), ("a", "new"), ("d", "fourth")):
        pool.remember(pooled(content_id, text))
    assert pool.snapshot() == (pooled("c", "third"), pooled("a", "new"), pooled("d", "fourth"))


def test_pool_preserves_original_candidate_and_truncation():
    pool = CallMemoryPool()
    original = candidate("a", "前缀", truncated=True)
    batch = MemoryCandidates((original, candidate("b", "未选中")), True, ("token_limit",))
    selected = SelectedMemories((SelectedMemory(original.object, original.materials, True),), (), 0, True)

    pool.remember_selection(batch, selected)
    assert pool.snapshot()[0].candidate is original
    assert pool.candidates() == (MemoryCandidates((original,), True, ("token_limit",)),)


def test_pool_keeps_complete_hit_when_related_duplicate_is_truncated():
    pool = CallMemoryPool()
    full = candidate("a", "完整正文")
    duplicate = candidate("a", "完整", truncated=True)
    batch = MemoryCandidates((full, duplicate), True, ("token_limit",))
    selected = SelectedMemories((SelectedMemory(full.object, full.materials, False),), (), 0, True)
    pool.remember_selection(batch, selected)
    assert pool.candidates() == (MemoryCandidates((full,), True, ("token_limit",)),)
