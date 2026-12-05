"""双路名次融合和有限聊天关联，不调用重排或生成模型。"""

from collections import defaultdict

from src.infrastructure.persistence.memory.errors import IndexConfigurationConflict
from src.infrastructure.persistence.memory.records import MemorySnapshot
from src.infrastructure.persistence.memory.store import MemoryStore
from src.utils.logger import get_logger

from ._presentation import MemorySearchConfig, candidate, limit_candidates
from ._query import matches, visible
from .contracts import MemoryAccess, MemoryCandidates, MemoryQuery

logger = get_logger(__name__)


def permitted(snapshot: MemorySnapshot, access: MemoryAccess, query: MemoryQuery) -> tuple[dict, dict]:
    """对象与内容均需可见，返回内部字典供本次召回和扩展使用。"""
    objects = {o["id"]: o for o in snapshot.objects if visible(o, access, query.scopes)}
    nodes = {n["id"]: n for n in snapshot.contents if n["object_id"] in objects and visible(n, access, query.scopes)}
    return objects, nodes


def require_ready(snapshot: MemorySnapshot, nodes: dict) -> dict:
    """相关范围只要有缺失或未就绪片段就失败，不能返回伪造空结果。"""
    chunks = {r["id"]: r for r in snapshot.chunks if r["content_id"] in nodes}
    if any(n["index_state"] != "ready" for n in nodes.values()):
        raise IndexConfigurationConflict("content index pending; retry or explicitly rebuild")
    if {r["content_id"] for r in chunks.values()} != set(nodes) or any(
        r["index_state"] != "ready" for r in chunks.values()
    ):
        raise IndexConfigurationConflict("content projection missing or pending")
    return chunks


def fused(vector: list, keyword: list, maximum: int) -> list[str]:
    """按 QwenRAG 的 RRF 常数 60 融合；同分按稳定片段标识排序。"""
    scores: dict[str, float] = defaultdict(float)
    for channel in (vector, keyword):
        for rank, hit in enumerate(channel, 1):
            scores[hit.chunk_id] += 1 / (60 + rank)
    return sorted(scores, key=lambda key: (-scores[key], key))[:maximum]


async def retrieve(
    store: MemoryStore,
    access: MemoryAccess,
    query: MemoryQuery,
    maximum: int,
    association: str,
    config: MemorySearchConfig,
) -> MemoryCandidates:
    """查询前限制两路范围，返回前复核权限和正本，按名次追加同轮另一侧。"""
    snapshot = await store.snapshot()
    objects, allowed = permitted(snapshot, access, query)
    if query.object_ref and query.object_ref.node_id not in objects:
        raise LookupError("object missing or inaccessible")
    seeds = {key: node for key, node in allowed.items() if matches(node, objects[node["object_id"]], query)}
    chunks = require_ready(snapshot, seeds)
    if not query.text.strip():
        direct = sorted(seeds, key=lambda key: (seeds[key]["position"], key))[:maximum]
        # 精确读取也要核验向量，不因绕过相似度查询掩盖损坏。
        await store.verify_contents(set(seeds))
    else:
        pool = max(config.pool_size, maximum)
        vector, keyword = await store.recall(query.text, set(chunks), pool, pool)
        keys = fused(vector, keyword, maximum)
        direct = [chunks[key]["content_id"] for key in keys]
        logger.debug("memory retrieval vector=%s keyword=%s direct=%s", vector, keyword, keys)
    latest = await store.snapshot()
    objects, allowed = permitted(latest, access, query)
    direct = [
        key for key in direct if key in allowed and matches(allowed[key], objects[allowed[key]["object_id"]], query)
    ]
    result_ids = list(direct)
    if association == "context":
        for key in direct:
            node = allowed[key]
            if objects[node["object_id"]]["kind"] == "chat_round":
                related = sorted(
                    (n for n in allowed.values() if n["object_id"] == node["object_id"] and n["id"] != key),
                    key=lambda n: (n["position"], n["id"]),
                )
                result_ids.extend(n["id"] for n in related)
                logger.debug("memory association origin=%s related=%s", key, [n["id"] for n in related])
    require_ready(latest, {key: allowed[key] for key in result_ids})
    await store.verify_contents(set(result_ids))
    items = [candidate(allowed[key], objects[allowed[key]["object_id"]]) for key in result_ids]
    return limit_candidates(items, config, association)
