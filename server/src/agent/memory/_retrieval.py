"""双路名次融合和有限聊天关联，不调用重排或生成模型。"""

import re
from collections import defaultdict

from src.infrastructure.persistence.memory.errors import IndexConfigurationConflict
from src.infrastructure.persistence.memory.records import MemorySnapshot
from src.infrastructure.persistence.memory.store import MemoryStore
from src.utils.logger import get_logger

from ._aliases import term_pattern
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


async def require_song_scope_ready(store: MemoryStore, query: MemoryQuery) -> None:
    if "public" in query.scopes and (not query.kinds or "song" in query.kinds):
        await store.require_songs_ready(query.song_id, query.object_ref.node_id if query.object_ref else None)


def exact_song_names(seeds: dict, text: str) -> list[str]:
    names = []
    for key, node in seeds.items():
        if node["content_kind"] == "song_identity":
            terms = node["content"].splitlines()
            if any(term and term in text and re.search(term_pattern(term), text) for term in terms):
                names.append(key)
    return sorted(names)


async def direct_hits(store, query, expanded, seeds, chunks, maximum, config) -> list[str]:
    if not query.text.strip():
        target = "song_id" if query.song_id is not None else "object_ref"
        logger.debug("memory exact read target=%s content_ids=%s", target, sorted(seeds))
        priorities = {"introduction": 0, "song_identity": 1, "lyrics": 2}
        return sorted(seeds, key=lambda key: (priorities.get(seeds[key]["content_kind"], seeds[key]["position"]), key))[
            :maximum
        ]
    text = query.text.strip()
    exact = exact_song_names(seeds, text)
    full_names = [key for key in exact if text in seeds[key]["content"].splitlines()]
    if exact:
        logger.debug("memory exact song-name hits=%s", full_names or exact)
    if full_names:
        return await merge_exact_names(store, expanded, seeds, chunks, full_names, maximum, config)
    # 一段歌词本身可能包含歌名。完整匹配该段正文时依然优先召回歌词窗口。
    lyric_ids = {key for key, node in seeds.items() if node["content_kind"] == "lyrics" and text in node["content"]}
    direct = await ranked_content(store, expanded, chunks, max(config.pool_size, maximum))
    direct = [key for key in direct if key not in exact]
    lyric_hits = [key for key in direct if key in lyric_ids]
    return (lyric_hits + exact + [key for key in direct if key not in lyric_ids])[:maximum]


async def ranked_content(store, expanded, chunks, pool) -> list[str]:
    vector, keyword = await store.recall(expanded, set(chunks), pool, pool)
    ranked = fused(vector, keyword, pool * 2)
    logger.debug("memory dual-channel vector=%s keyword=%s direct=%s", vector, keyword, ranked)
    return [chunks[key]["content_id"] for key in ranked]


async def merge_exact_names(store, expanded, seeds, chunks, names, maximum, config) -> list[str]:
    named_objects = {seeds[key]["object_id"] for key in names}
    ranked = await ranked_content(store, expanded, chunks, max(config.pool_size, maximum))
    other = (key for key in ranked if seeds[key]["object_id"] not in named_objects)
    return list(dict.fromkeys([*names, *other]))[:maximum]


def context_ids(direct: list[str], allowed: dict, objects: dict) -> list[str]:
    related = []
    for key in direct:
        node = allowed[key]
        kind = objects[node["object_id"]]["kind"]
        lyric_hit = kind == "song" and node["content_kind"] == "lyrics"
        if kind != "chat_round" and not lyric_hit:
            continue
        members = sorted(
            (n for n in allowed.values() if n["object_id"] == node["object_id"] and n["id"] != key),
            key=lambda n: (n["position"], n["id"]),
        )
        if lyric_hit:
            members = [
                n
                for n in members
                if n["content_kind"] in ("song_identity", "introduction")
                and n["id"] not in direct
                and n["id"] not in related
            ]
        related.extend(n["id"] for n in members)
        logger.debug("memory association origin=%s related=%s", key, [n["id"] for n in members])
    return related


async def retrieve(
    store: MemoryStore,
    access: MemoryAccess,
    query: MemoryQuery,
    maximum: int,
    association: str,
    config: MemorySearchConfig,
    expanded: str,
) -> MemoryCandidates:
    """查询前限制两路范围，返回前复核权限和正本状态。"""
    await require_song_scope_ready(store, query)
    snapshot = await store.snapshot()
    objects, allowed = permitted(snapshot, access, query)
    seeds = {key: node for key, node in allowed.items() if matches(node, objects[node["object_id"]], query)}
    if not seeds and (query.object_ref or query.song_id is not None):
        raise PermissionError("object missing or inaccessible")
    chunks = require_ready(snapshot, seeds)
    if not query.text.strip():
        await store.verify_contents(set(seeds))
    direct = await direct_hits(store, query, expanded, seeds, chunks, maximum, config)
    latest = await store.snapshot()
    objects, allowed = permitted(latest, access, query)
    direct = [
        key for key in direct if key in allowed and matches(allowed[key], objects[allowed[key]["object_id"]], query)
    ]
    if not direct and not query.text.strip():
        raise PermissionError("object missing or inaccessible")
    result_ids = direct + (context_ids(direct, allowed, objects) if association == "context" else [])
    require_ready(latest, {key: allowed[key] for key in result_ids})
    await store.verify_contents(set(result_ids))
    await require_song_scope_ready(store, query)
    items = [candidate(allowed[key], objects[allowed[key]["object_id"]]) for key in result_ids]
    return limit_candidates(items, config, association)
