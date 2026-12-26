"""双路名次融合和有限聊天关联，不调用重排或生成模型。"""

import re
from collections import defaultdict
from dataclasses import replace

from src.infrastructure.persistence.memory.errors import IndexConfigurationConflict
from src.infrastructure.persistence.memory.records import MemorySnapshot, SearchScope, SearchSnapshot
from src.infrastructure.persistence.memory.store import MemoryStore
from src.utils.logger import get_logger

from ._aliases import term_pattern
from ._dynamic import dynamic_allowed, dynamic_order
from ._presentation import MemorySearchConfig, candidate, citywalk_order, limit_candidates
from ._query import content_visible, matches, object_visible
from .contracts import DynamicPermissionReader, MemoryAccess, MemoryCandidates, MemoryNodeRef, MemoryQuery, RecallCounts

logger = get_logger(__name__)


def search_scope(access: MemoryAccess, query: MemoryQuery) -> SearchScope:
    return SearchScope(
        access.character_id,
        access.user_id,
        query.scopes,
        query.kinds,
        query.object_ref.node_id if query.object_ref else None,
        query.song_id,
        query.event_id,
        bool(query.text.strip()) and not (query.date_from or query.date_to),
    )


def permitted(
    snapshot: MemorySnapshot | SearchSnapshot, access: MemoryAccess, scopes: tuple[str, ...]
) -> tuple[dict, dict]:
    """对象与内容均需可见，返回内部字典供本次召回和扩展使用。"""
    objects = {o["id"]: o for o in snapshot.objects if object_visible(o, access, scopes)}
    nodes = {
        n["id"]: n
        for n in snapshot.contents
        if n["object_id"] in objects and content_visible(n, objects[n["object_id"]], access, scopes)
    }
    return objects, nodes


def require_ready(snapshot: MemorySnapshot | SearchSnapshot, nodes: dict) -> dict:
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
    if query.event_id is None and "public" in query.scopes and (not query.kinds or "song" in query.kinds):
        await store.require_songs_ready(query.song_id, query.object_ref.node_id if query.object_ref else None)


def exact_song_names(seeds: dict, text: str) -> list[str]:
    names = []
    for key, node in seeds.items():
        if node["content_kind"] == "song_identity":
            terms = node["content"].splitlines()
            if any(term and term in text and re.search(term_pattern(term), text) for term in terms):
                names.append(key)
    return sorted(names)


def exact_content_ids(query: MemoryQuery, seeds: dict, maximum: int) -> list[str]:
    target = "object_ref"
    if query.song_id is not None:
        target = "song_id"
    elif query.event_id is not None:
        target = "event_id"
    logger.debug("memory exact read target=%s content_ids=%s", target, sorted(seeds))
    priorities = {"introduction": 0, "song_identity": 1, "lyrics": 2}
    ordered = sorted(
        seeds.values(),
        key=lambda node: (
            citywalk_order(node)
            if node["content_kind"] in ("summary", "observation")
            else (priorities.get(node["content_kind"], node["position"]), node["id"])
        ),
    )
    return [node["id"] for node in ordered[:maximum]]


async def direct_hits(store, query, expanded, seeds, chunks, maximum, config) -> tuple[list[str], RecallCounts]:
    if not query.text.strip():
        return exact_content_ids(query, seeds, maximum), RecallCounts()
    text = query.text.strip()
    exact = exact_song_names(seeds, text)
    full_names = [key for key in exact if text in seeds[key]["content"].splitlines()]
    if exact:
        logger.debug("memory exact song-name hits=%s", full_names or exact)
    if full_names:
        return await merge_exact_names(store, expanded, seeds, chunks, full_names, maximum, config)
    # 一段歌词本身可能包含歌名。完整匹配该段正文时依然优先召回歌词窗口。
    lyric_ids = {key for key, node in seeds.items() if node["content_kind"] == "lyrics" and text in node["content"]}
    direct, counts = await ranked_content(store, expanded, chunks, max(config.pool_size, maximum))
    direct = [key for key in direct if key not in exact]
    lyric_hits = [key for key in direct if key in lyric_ids]
    return (lyric_hits + exact + [key for key in direct if key not in lyric_ids])[:maximum], counts


async def ranked_content(store, expanded, chunks, pool) -> tuple[list[str], RecallCounts]:
    vector, keyword = await store.recall(expanded, chunks, pool, pool)
    ranked = fused(vector, keyword, pool * 2)
    logger.debug("memory dual-channel vector=%s keyword=%s direct=%s", vector, keyword, ranked)
    return await store.resolve_ranked(ranked), RecallCounts(len(vector), len(keyword), len(ranked))


async def merge_exact_names(store, expanded, seeds, chunks, names, maximum, config) -> tuple[list[str], RecallCounts]:
    named_objects = {seeds[key]["object_id"] for key in names}
    ranked, counts = await ranked_content(store, expanded, chunks, max(config.pool_size, maximum))
    other = (key for key in ranked if key not in seeds or seeds[key]["object_id"] not in named_objects)
    return list(dict.fromkeys([*names, *other]))[:maximum], counts


def dynamic_context(node, members, character_id):
    if node["content_kind"] != "comment":
        return []
    return sorted(
        (member for member in members if is_dynamic_context(node, member, character_id)),
        key=lambda member: (
            member["content_kind"] != "post",
            member["id"] != node["reply_to_content_id"],
            dynamic_order(member),
        ),
    )


def is_dynamic_context(node, member, character_id):
    author = member["material_map"][0]
    return (
        member["content_kind"] == "post"
        or member["id"] == node["reply_to_content_id"]
        or (
            member["reply_to_content_id"] == node["id"]
            and author["speaker"] == "character"
            and author["speaker_id"] == character_id
        )
    )


def context_by_hit(direct: list[str], allowed: dict, objects: dict, character_id: str) -> dict[str, list[str]]:
    members_by_object = defaultdict(list)
    for node in allowed.values():
        members_by_object[node["object_id"]].append(node)
    related = {}
    for key in direct:
        node = allowed[key]
        kind = objects[node["object_id"]]["kind"]
        members = members_by_object[node["object_id"]]
        if kind == "dynamic_thread":
            members = dynamic_context(node, members, character_id)
        else:
            members = regular_context(node, members, kind)
        related[key] = [member["id"] for member in members]
    return related


def regular_context(node, members, kind):
    associated_kinds = {
        ("chat_round", "user_turn"): ("character_turn",),
        ("chat_round", "character_turn"): ("user_turn",),
        ("song", "lyrics"): ("song_identity", "introduction"),
        ("citywalk", "observation"): ("summary",),
    }
    allowed_kinds = associated_kinds.get((kind, node["content_kind"]), ())
    return sorted(
        (member for member in members if member["content_kind"] in allowed_kinds),
        key=lambda member: (member["position"], member["id"]),
    )


async def retrieve(
    store: MemoryStore,
    access: MemoryAccess,
    query: MemoryQuery,
    maximum: int | None,
    association: str,
    config: MemorySearchConfig,
    expanded: str,
    dynamic_permissions: DynamicPermissionReader | None,
) -> MemoryCandidates:
    """查询前限制两路范围，返回前复核权限和正本状态。"""
    if association == "complete_object":
        return await complete_object(store, access, query, config, dynamic_permissions)
    await require_song_scope_ready(store, query)
    snapshot = await store.search_snapshot(search_scope(access, query))
    objects, allowed = permitted(snapshot, access, query.scopes)
    seeds = {key: node for key, node in allowed.items() if matches(node, objects[node["object_id"]], query)}
    permitted_ids = await dynamic_allowed(dynamic_permissions, access, objects, seeds, query.scopes)
    seeds = {key: node for key, node in seeds.items() if key in permitted_ids}
    validate_exact_target(query, objects, seeds)
    chunks = snapshot.static_hits
    chunks.update(require_ready(snapshot, seeds))
    if not query.text.strip():
        await store.verify_ready(set(seeds))
    direct, counts = await direct_hits(store, query, expanded, seeds, chunks, maximum, config)
    latest = await store.read_recalled(
        set(direct), include_related=association in ("context", "reply"), event_id=query.event_id
    )
    objects, allowed = permitted(latest, access, query.scopes)
    direct = [
        key for key in direct if key in allowed and matches(allowed[key], objects[allowed[key]["object_id"]], query)
    ]
    origins = direct
    if association == "reply":
        origins = [key for key in direct if objects[allowed[key]["object_id"]]["kind"] != "chat_round"]
    related = context_by_hit(origins, allowed, objects, access.character_id) if association != "none" else {}
    considered = set(direct)
    considered.update(key for members in related.values() for key in members)
    nodes = {key: allowed[key] for key in considered}
    permitted_ids = await dynamic_allowed(dynamic_permissions, access, objects, nodes, query.scopes)
    direct, result_ids = authorized_context(direct, related, permitted_ids)
    verified = {key: allowed[key] for key in result_ids}
    require_ready(latest, verified)
    await store.verify_ready(set(verified))
    await require_song_scope_ready(store, query)

    # 索引核对可能等待磁盘读写。呈现前只复核已核对的内容及其业务权限。
    permitted_ids = await dynamic_allowed(dynamic_permissions, access, objects, verified, query.scopes)
    direct, result_ids = authorized_context(direct, related, permitted_ids, log_paths=True)
    if not query.text.strip() or query.event_id is not None:
        validate_exact_target(query, objects, direct)
    items = [candidate(verified[key], objects[verified[key]["object_id"]]) for key in result_ids]
    result = limit_candidates(items, config, association)
    return replace(result, counts=replace(counts, direct=len(set(direct))))


def authorized_context(direct, related, permitted_ids, *, log_paths=False):
    direct = [key for key in direct if key in permitted_ids]
    seen = set(direct)
    result_ids = list(direct)
    for origin in direct:
        added = [key for key in related.get(origin, ()) if key in permitted_ids and key not in seen]
        seen.update(added)
        result_ids.extend(added)
        if log_paths and added:
            logger.debug("memory association origin=%s related=%s", origin, added)
    return direct, result_ids


def validate_exact_target(query: MemoryQuery, objects: dict, matched) -> None:
    if query.event_id is not None:
        if not any(obj["kind"] == "citywalk" and obj["source_record_id"] == query.event_id for obj in objects.values()):
            raise PermissionError("object missing or inaccessible")
    elif not matched and (query.object_ref or query.song_id is not None):
        raise PermissionError("object missing or inaccessible")


async def complete_object(store, access, query, config, dynamic_permissions) -> MemoryCandidates:
    snapshot = await store.search_snapshot(search_scope(access, query), full=True)
    objects, allowed = permitted(snapshot, access, query.scopes)
    obj = objects.get(query.object_ref.node_id)
    if obj is None:
        raise PermissionError("object missing or inaccessible")
    nodes = {key: node for key, node in allowed.items() if node["object_id"] == obj["id"]}
    if obj["kind"] == "dynamic_thread" and not await dynamic_allowed(
        dynamic_permissions, access, objects, nodes, query.scopes
    ):
        raise PermissionError("object missing or inaccessible")
    if obj["kind"] != "citywalk":
        raise ValueError("complete_object requires a citywalk object")
    require_ready(snapshot, nodes)
    await store.verify_ready(set(nodes))
    ordered = sorted(nodes.values(), key=citywalk_order)
    logger.debug("memory complete citywalk object=%s content_ids=%s", obj["id"], [node["id"] for node in ordered])
    return limit_candidates([candidate(node, obj) for node in ordered], config, "complete_object")


async def locate_citywalk(store, access, query: MemoryQuery, clue: str) -> tuple[MemoryNodeRef, ...]:
    """在授权且符合日期的活动中按站点线索定位，返回完整的匹配集合。"""
    snapshot = await store.search_snapshot(search_scope(access, query), full=True)
    objects, allowed = permitted(snapshot, access, query.scopes)
    locations: dict[str, set[str]] = defaultdict(set)
    for node in allowed.values():
        obj = objects[node["object_id"]]
        if matches(node, obj, query):
            names = locations[obj["id"]]
            if node["content_kind"] == "observation":
                names.add(node["content"].split("\n", 1)[0])
    return tuple(
        MemoryNodeRef("object", key)
        for key, names in sorted(locations.items())
        if not clue or any(clue in name for name in names)
    )
