"""通过本次供应商尝试编号关联重排前后的计数。只记录长度、数量和排名。"""

from contextlib import contextmanager
from contextvars import ContextVar
from dataclasses import asdict, dataclass


@dataclass
class RerankMetrics:
    batches: int
    vector: int
    keyword: int
    fused: int
    direct: int
    candidates: int
    inherited: int
    recent_excluded: int
    grouped: int
    documents: int
    duplicates: int
    query_chars: int
    topic_chars: int
    history_chars: int
    profile_chars: int
    document_chars: int
    selected: int | None = None
    materials: int | None = None
    prompt_chars: int | None = None
    selection_units: int | None = None
    original_ranks: tuple[int | None, ...] | None = None


_current = ContextVar("rerank_attempt", default=None)


@contextmanager
def measure_rerank(metrics):
    attempts = []
    token = _current.set(attempts)
    try:
        yield
    finally:
        _current.reset(token)
        for store, key in attempts:
            store.record_rerank(key, asdict(metrics))


def bind_rerank_attempt(store, key):
    attempts = _current.get()
    if attempts is not None:
        attempts.append((store, key))
