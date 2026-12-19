"""通话召回测试所需的有标识候选。"""

from src.agent.context.memory_pool import CallMemory
from src.agent.memory.contracts import MemoryCandidate, MemoryContentView, MemoryNodeRef, MemoryObjectView


def candidate(content_id, text, *, truncated=False):
    return MemoryCandidate(
        MemoryObjectView(MemoryNodeRef("object", "object-" + content_id), "fact", None, None),
        "statement",
        (MemoryContentView(MemoryNodeRef("content", content_id), text, None, None, None),),
        truncated,
    )


def pooled(content_id, text):
    return CallMemory(candidate(content_id, text), False, ())
