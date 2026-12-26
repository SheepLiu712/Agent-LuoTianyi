"""复核已召回材料，按回复任务重排并分配预算。"""

import json
from dataclasses import asdict, replace

from src.domain.dynamic_access import DynamicDenial
from src.infrastructure.models.rerank import RerankHit, RerankModule, RerankResponse
from src.infrastructure.observability.rerank_metrics import RerankMetrics, measure_rerank
from src.infrastructure.persistence.memory.records import ContentRow, ObjectRow
from src.infrastructure.persistence.memory.store import MemoryStore

from ._dynamic import dynamic_denials, dynamic_order
from ._input import identifier, material, source
from ._presentation import MemorySearchConfig, candidate, citywalk_order, render_selected
from ._query import ALL_SCOPES, content_visible, object_visible
from ._retrieval import context_by_hit, permitted, require_ready
from .contracts import (
    DynamicPermissionReader,
    ExcludedMemory,
    MemoryAccess,
    MemoryBudget,
    MemoryCandidate,
    MemoryCandidates,
    MemoryContentView,
    MemoryNodeRef,
    MemoryObjectView,
    MemorySelectionContext,
    SelectedMemories,
    SelectedMemory,
)


def _check_ref(ref: MemoryNodeRef, node_type: str) -> None:
    if not isinstance(ref, MemoryNodeRef):
        raise TypeError("candidate references must be MemoryNodeRef")
    if ref.node_type != node_type:
        raise ValueError(f"candidate reference must identify a {node_type} node")
    identifier(ref.node_id, "node_id")


def _check_candidate(item: MemoryCandidate) -> None:
    if not isinstance(item, MemoryCandidate) or not isinstance(item.object, MemoryObjectView):
        raise TypeError("candidates must contain MemoryCandidate with MemoryObjectView")
    _check_ref(item.object.ref, "object")
    if not isinstance(item.materials, tuple) or type(item.truncated) is not bool:
        raise TypeError("candidate requires a materials tuple and a boolean truncated flag")
    if not item.materials:
        raise ValueError("candidate materials must not be empty")
    for entry in item.materials:
        if not isinstance(entry, MemoryContentView) or not isinstance(entry.text, str):
            raise TypeError("candidate materials must be MemoryContentView with string text")
        _check_ref(entry.content_ref, "content")
        if entry.content_ref != item.materials[0].content_ref:
            raise ValueError("candidate materials must reference the same content node")


def validate_selection(
    access: MemoryAccess,
    candidates: tuple[MemoryCandidates, ...],
    context: MemorySelectionContext,
    budget: MemoryBudget,
    character_ids: frozenset[str],
) -> None:
    if not isinstance(access, MemoryAccess) or not isinstance(candidates, tuple):
        raise TypeError("select requires MemoryAccess and a tuple of candidate batches")
    if not isinstance(context, MemorySelectionContext) or not isinstance(budget, MemoryBudget):
        raise TypeError("select requires MemorySelectionContext and MemoryBudget")
    identifier(access.character_id, "character_id")
    identifier(access.user_id, "user_id", optional=True)
    if access.character_id not in character_ids:
        raise ValueError("unknown character")
    _validate_context(context)
    if any(type(limit) is not int or limit <= 0 for limit in (budget.max_items, budget.max_tokens)):
        raise ValueError("selection budget limits must be positive integers")
    for batch in candidates:
        _validate_batch(batch)


def _validate_context(context: MemorySelectionContext) -> None:
    identifier(context.reply_text, "reply_text")
    if not isinstance(context.complete_chat_rounds, bool):
        raise TypeError("complete_chat_rounds must be a bool")
    if not isinstance(context.user_profile, str):
        raise TypeError("user_profile must be a string")
    if not isinstance(context.recent_materials, tuple) or not isinstance(context.present_source_refs, tuple):
        raise TypeError("recent_materials and present_source_refs must be tuples")
    if not isinstance(context.previous_content_refs, tuple):
        raise TypeError("previous_content_refs must be a tuple")
    for ref in context.previous_content_refs:
        _check_ref(ref, "content")
    for entry in context.recent_materials:
        material(entry)
    for ref in context.present_source_refs:
        source(ref)


def _validate_batch(batch: MemoryCandidates) -> None:
    if not isinstance(batch, MemoryCandidates):
        raise TypeError("candidates must contain MemoryCandidates")
    if not isinstance(batch.items, tuple) or type(batch.truncated) is not bool:
        raise TypeError("candidate batch requires an items tuple and a boolean truncated flag")
    for item in batch.items:
        _check_candidate(item)


def _supplied_prefix(supplied: MemoryCandidate, stored: MemoryCandidate) -> tuple[MemoryContentView, ...]:
    size = len(supplied.materials)
    if size > len(stored.materials) or (not supplied.truncated and size != len(stored.materials)):
        raise ValueError("candidate material count does not match the stored prefix")
    kept = []
    for index, (actual, received) in enumerate(zip(stored.materials, supplied.materials)):
        if supplied.truncated and index == size - 1:
            matches = bool(received.text) and actual.text.startswith(received.text)
        else:
            matches = actual.text == received.text
        if not matches:
            raise ValueError("candidate text does not match the stored prefix")
        kept.append(replace(actual, text=received.text))
    return tuple(kept)


def _merge_supplied(
    items: list[MemoryCandidate], stored: MemoryCandidate, row: ContentRow, present: set[tuple[str, str]]
) -> MemoryCandidate:
    prefixes = [_supplied_prefix(item, stored) for item in items]
    longest = max(prefixes, key=lambda prefix: (len(prefix), len(prefix[-1].text)))
    materials = tuple(
        entry
        for entry, mapping in zip(longest, row["material_map"])
        if (mapping["source_namespace"], mapping["source_record_id"]) not in present
    )
    return replace(stored, materials=materials, truncated=all(item.truncated for item in items))


def _group(
    items: tuple[MemoryCandidate, ...],
    objects: dict[str, ObjectRow],
    contents: dict[str, ContentRow],
    present: set[tuple[str, str]],
    denials: dict[str, DynamicDenial],
) -> tuple[tuple[tuple[MemoryCandidate, ...], ...], list[ExcludedMemory], int]:
    by_content, excluded = _group_by_content(items, objects, contents, denials)
    groups = {}
    removed = 0
    for ref, supplied in by_content.items():
        row = contents[ref.node_id]
        obj = objects[row["object_id"]]
        stored = candidate(row, obj)
        kept = _merge_supplied(supplied, stored, row, present)
        removed += max(len(item.materials) for item in supplied) - len(kept.materials)
        if not kept.materials:
            excluded.append(ExcludedMemory(ref, "already_in_context"))
            continue
        key = (obj["source_namespace"], obj["source_record_id"]) if obj["kind"] == "dynamic_thread" else obj["id"]
        groups.setdefault(key, []).append((selection_order(obj, row), kept))
    return tuple(_ordered_group(entries, excluded) for entries in groups.values()), excluded, removed


def _group_by_content(items, objects, contents, denials):
    by_content: dict[MemoryNodeRef, list[MemoryCandidate]] = {}
    excluded = []
    for item in items:
        ref = item.materials[0].content_ref
        row = contents.get(ref.node_id)
        obj = objects.get(row["object_id"]) if row is not None else None
        if row is None or obj is None:
            excluded.append(ExcludedMemory(ref, "unavailable"))
            continue
        if (row["object_id"], row["content_kind"], obj["kind"]) != (
            item.object.ref.node_id,
            item.content_kind,
            item.object.kind,
        ):
            raise ValueError("candidate object or content kind does not match stored identity")
        if ref.node_id in denials:
            excluded.append(ExcludedMemory(ref, denials[ref.node_id]))
            continue
        duplicates = by_content.setdefault(ref, [])
        if duplicates:
            excluded.append(ExcludedMemory(ref, "duplicate"))
        duplicates.append(item)
    return by_content, excluded


def _ordered_group(entries, excluded):
    ordered = [item for _, item in sorted(entries, key=lambda entry: entry[0])]
    roots = [item for item in ordered if item.content_kind == "post"]
    if len(roots) < 2:
        return tuple(ordered)
    root = max(roots, key=lambda item: (len(item.materials[0].text), not item.truncated))
    excluded.extend(ExcludedMemory(item.materials[0].content_ref, "duplicate") for item in roots if item is not root)
    return (root, *(item for item in ordered if item.content_kind != "post"))


def selection_order(obj, row):
    if obj["kind"] == "citywalk":
        return citywalk_order(row)
    if obj["kind"] == "dynamic_thread":
        return dynamic_order(row)
    return row["position"], row["id"]


def _merge(group: tuple[MemoryCandidate, ...]) -> SelectedMemory:
    return SelectedMemory(
        group[0].object,
        tuple(entry for item in group for entry in item.materials),
        any(item.truncated for item in group),
    )


def _json(value) -> str:
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), default=lambda d: d.isoformat())


def _count(items: list[SelectedMemory], source_truncated: bool, config: MemorySearchConfig) -> int:
    # 预算计量进入回复的正文、标签和截断状态，排除诊断与派生计数不占回复预算。
    body = _json({"items": [asdict(item) for item in items], "source_truncated": source_truncated})
    return _token_count(body, config)


def _token_count(body: str, config: MemorySearchConfig) -> int:
    count = config.count_tokens(body)
    if type(count) is not int or count < 0:
        raise ValueError("token counter must return a nonnegative integer")
    return count


def _apply_budget(
    units: tuple[SelectedMemory | None, ...],
    hits: RerankResponse,
    excluded: list[ExcludedMemory],
    source_truncated: bool,
    budget: MemoryBudget,
    config: MemorySearchConfig,
) -> SelectedMemories:
    selected = []
    count = 0
    for hit in sorted(hits, key=lambda hit: hit.score, reverse=True):
        unit = units[hit.index]
        if unit is None:
            continue
        if len(selected) < budget.max_items:
            size = _count([*selected, unit], source_truncated, config)
            if size <= budget.max_tokens:
                selected.append(unit)
                count = size
                continue
        excluded.extend(ExcludedMemory(ref, "budget") for ref in _content_refs(unit))
    ranked = {hit.index for hit in hits}
    for index, unit in enumerate(units):
        if unit is not None and index not in ranked:
            excluded.extend(ExcludedMemory(ref, "irrelevant") for ref in _content_refs(unit))
    return SelectedMemories(tuple(selected), tuple(excluded), count, source_truncated)


def _content_refs(unit: SelectedMemory) -> tuple[MemoryNodeRef, ...]:
    return tuple(dict.fromkeys(entry.content_ref for entry in unit.materials))


async def selection_denials(reader, access, requested, objects, contents) -> dict[str, DynamicDenial]:
    denials: dict[str, DynamicDenial] = {}
    visible_nodes = {}
    for key in requested:
        row = contents.get(key)
        obj = objects.get(row["object_id"]) if row is not None else None
        if obj is None:
            denials[key] = "unavailable"
        elif object_visible(obj, access, ALL_SCOPES) and content_visible(row, obj, access, ALL_SCOPES):
            visible_nodes[key] = row
        else:
            denials[key] = "access_revoked"
    denials.update(await dynamic_denials(reader, access, objects, visible_nodes, ALL_SCOPES))
    return denials


async def recheck_dynamic_groups(store, reader, access, groups, units, excluded):
    requested = {
        item.materials[0].content_ref.node_id
        for group in groups
        if group[0].object.kind == "dynamic_thread"
        for item in group
    }
    if not requested:
        return units
    object_rows, content_rows = await store.read_contents_and_objects(requested)
    objects = {row["id"]: row for row in object_rows}
    contents = {row["id"]: row for row in content_rows}
    denied = await selection_denials(reader, access, requested, objects, contents)
    if not denied:
        return units
    updated = []
    for group, unit in zip(groups, units):
        if unit.object.kind == "dynamic_thread":
            group = tuple(item for item in group if item.materials[0].content_ref.node_id not in denied)
            unit = _merge(group) if group else None
        updated.append(unit)
    excluded.extend(ExcludedMemory(MemoryNodeRef("content", key), denied[key]) for key in sorted(denied))
    return tuple(updated)


def _rank_groups(candidates, units):
    """同组每条输入仅计最佳名次，融合得分相同优先最近输入。"""
    owners = {ref: i for i, unit in enumerate(units) for ref in _content_refs(unit)}
    scores = [0.0] * len(units)
    latest = [0] * len(units)
    for index, batch in enumerate(candidates):
        seen = set()
        for rank, item in enumerate(batch.items, 1):
            owner = owners.get(item.materials[0].content_ref)
            if owner is not None and owner not in seen:
                scores[owner] += 1 / (60 + rank)
                latest[owner] = index
                seen.add(owner)
    return sorted(range(len(units)), key=lambda i: (scores[i], latest[i]), reverse=True)


def _fit_groups(candidates, groups, units, texts, remaining, excluded, config):
    """按整组分配重排额度，保留原始顺序，让模型索引与权限复核一一对应。"""
    kept = set()
    for i in _rank_groups(candidates, units):
        size = _token_count(texts[i], config)
        if size <= remaining:
            kept.add(i)
            remaining -= size
        else:
            excluded.extend(ExcludedMemory(ref, "budget") for ref in _content_refs(units[i]))
    indices = sorted(kept)
    return tuple(groups[i] for i in indices), tuple(units[i] for i in indices), tuple(texts[i] for i in indices)


def _rerank_input(groups, query, config):
    units = tuple(_merge(group) for group in groups)
    texts = tuple(_json([{"speaker": entry.speaker, "text": entry.text} for entry in unit.materials]) for unit in units)
    total = sum(_token_count(part, config) for part in (query, *texts))
    return units, texts, total <= config.max_rerank_input_tokens


def _previous_candidates(refs, fresh, objects, contents, denials):
    # 只重建本轮未重复召回、仍可访问的正文。本轮的范围和截断优先。
    carried, excluded = [], []
    for ref in dict.fromkeys(refs):
        key = ref.node_id
        if key in fresh:
            continue
        if key in denials:
            excluded.append(ExcludedMemory(ref, denials[key]))
            continue
        row = contents[key]
        carried.append(candidate(row, objects[row["object_id"]]))
    return tuple(carried), excluded


async def _chat_peers(store, access, items, present, fresh, requested):
    """仅为入选的单侧聊天记忆读取另一侧，复核权限并去掉近期消息。"""
    direct = [
        unit.materials[0].content_ref.node_id
        for unit in items
        if unit.object.kind == "chat_round"
        and len(_content_refs(unit)) == 1
        and unit.materials[0].content_ref.node_id in fresh
    ]
    if not direct:
        return {}
    snapshot = await store.read_recalled(set(direct), include_related=True, event_id=None)
    objects, allowed = permitted(snapshot, access, ("user",))
    related = context_by_hit([key for key in direct if key in allowed], allowed, objects, access.character_id)
    nodes = {}
    peers = {}
    for key, ids in related.items():
        if not ids:
            continue
        (peer_id,) = ids
        # 传入过的另一侧可能已被截断或去重，不能从正本还原。
        if peer_id in requested:
            continue
        row = allowed[peer_id]
        item = candidate(row, objects[row["object_id"]])
        kept = _merge_supplied([item], item, row, present)
        if kept.materials:
            peers[key] = kept
            nodes[peer_id] = row
    if nodes:
        require_ready(snapshot, nodes)
        await store.verify_ready(set(nodes))
    return peers


def _fill_chat_rounds(result, peers, budget, config):
    """先锁定入选的直接命中，再按重排顺序尝试整侧补齐，不挤掉其他轮次。"""
    items = list(result.items)
    excluded = list(result.excluded)
    count = result.token_count
    for i, unit in enumerate(items):
        peer = peers.get(unit.materials[0].content_ref.node_id)
        if peer is None:
            continue
        materials = (
            peer.materials + unit.materials if peer.content_kind == "user_turn" else unit.materials + peer.materials
        )
        trial = items.copy()
        trial[i] = replace(unit, materials=materials)
        size = _count(trial, result.source_truncated, config)
        if size <= budget.max_tokens:
            items, count = trial, size
        else:
            excluded.append(ExcludedMemory(peer.materials[0].content_ref, "budget"))
    return replace(result, items=tuple(items), token_count=count, excluded=tuple(excluded))


async def select(
    store: MemoryStore,
    reranker: RerankModule | None,
    config: MemorySearchConfig | None,
    access: MemoryAccess,
    candidates: tuple[MemoryCandidates, ...],
    context: MemorySelectionContext,
    budget: MemoryBudget,
    dynamic_permissions: DynamicPermissionReader | None,
) -> SelectedMemories:
    items = tuple(item for batch in candidates for item in batch.items)
    source_truncated = any(batch.truncated for batch in candidates) or any(item.truncated for item in items)
    if not items and not context.previous_content_refs:
        return SelectedMemories((), (), 0, source_truncated)
    present = {(ref.namespace, ref.record_id) for ref in context.present_source_refs}
    fresh = {item.materials[0].content_ref.node_id for item in items}
    requested = fresh.union(ref.node_id for ref in context.previous_content_refs)
    object_rows, content_rows = await store.read_contents_and_objects(requested)
    objects = {row["id"]: row for row in object_rows}
    contents = {row["id"]: row for row in content_rows}
    denials = await selection_denials(dynamic_permissions, access, requested, objects, contents)
    carried, denied = _previous_candidates(context.previous_content_refs, fresh, objects, contents, denials)
    groups, excluded, removed = _group(items + carried, objects, contents, present, denials)
    excluded.extend(denied)
    if not groups:
        return SelectedMemories((), tuple(excluded), 0, source_truncated)
    if reranker is None or config is None:
        raise RuntimeError("select requires a reranker and the reply token counter")
    query = _json(
        {
            "reply_text": context.reply_text,
            "recent_materials": [{"speaker": entry.speaker, "text": entry.text} for entry in context.recent_materials],
            "user_profile": context.user_profile,
        }
    )
    units, texts, fits = _rerank_input(groups, query, config)
    if not fits and carried:
        # 预算不足时不挤占新召回的额度，也不拆分同一活动的关联材料。
        groups, excluded, removed = _group(items, objects, contents, present, denials)
        excluded.extend(denied)
        excluded.extend(ExcludedMemory(item.materials[0].content_ref, "budget") for item in carried)
        if not groups:
            return SelectedMemories((), tuple(excluded), 0, source_truncated)
        units, texts, fits = _rerank_input(groups, query, config)
    if not fits:
        remaining = config.max_rerank_input_tokens - _token_count(query, config)
        groups, units, texts = _fit_groups(candidates, groups, units, texts, remaining, excluded, config)
        if not units:
            return SelectedMemories((), tuple(excluded), 0, source_truncated)
    documents = tuple(dict.fromkeys(texts))
    metrics = _input_metrics(candidates, units, context, query, documents, removed, fresh)
    with measure_rerank(metrics):
        hits = await reranker.rerank(query, documents)
        if len(documents) != len(texts):
            hits = _expand_scores(texts, documents, hits)
        result = _apply_budget(units, hits, excluded.copy(), source_truncated, budget, config)
        peers = (
            await _chat_peers(store, access, result.items, present, fresh, requested)
            if context.complete_chat_rounds
            else {}
        )
        # 补齐可能等待磁盘读取，动态权限复核留在最后一次异步操作。
        verified = await recheck_dynamic_groups(store, dynamic_permissions, access, groups, units, excluded)
        if verified is not units:
            result = _apply_budget(verified, hits, excluded, source_truncated, budget, config)
        result = _fill_chat_rounds(result, peers, budget, config) if peers else result
        _record_selection(metrics, candidates, result)
        return result


def _expand_scores(texts, documents, hits):
    # 同一请求内完全相同的评分输入共用分数。缺失项仍缺失，同分按原候选次序。
    scores = {documents[hit.index]: hit.score for hit in hits}
    return tuple(RerankHit(i, scores[text]) for i, text in enumerate(texts) if text in scores)


def _input_metrics(candidates, units, context, query, documents, removed, fresh):
    history = [{"speaker": entry.speaker, "text": entry.text} for entry in context.recent_materials]
    inherited = sum(ref.node_id not in fresh for unit in units for ref in _content_refs(unit))
    return RerankMetrics(
        batches=len(candidates),
        vector=sum(batch.counts.vector for batch in candidates),
        keyword=sum(batch.counts.keyword for batch in candidates),
        fused=sum(batch.counts.fused for batch in candidates),
        direct=sum(batch.counts.direct for batch in candidates),
        candidates=sum(len(batch.items) for batch in candidates),
        inherited=inherited,
        recent_excluded=removed,
        grouped=len(units),
        documents=len(documents),
        duplicates=len(units) - len(documents),
        query_chars=len(query),
        topic_chars=len(context.reply_text),
        history_chars=len(_json(history)),
        profile_chars=len(context.user_profile),
        document_chars=sum(map(len, documents)),
    )


def _record_selection(metrics, candidates, result):
    ranks = {}
    for batch in candidates:
        for rank, item in enumerate(batch.items, 1):
            ref = item.materials[0].content_ref
            ranks[ref] = min(rank, ranks.get(ref, rank))
    metrics.original_ranks = tuple(
        min((ranks[ref] for ref in _content_refs(unit) if ref in ranks), default=None) for unit in result.items
    )
    metrics.selected = len(result.items)
    metrics.materials = sum(len(unit.materials) for unit in result.items)
    metrics.selection_units = result.token_count
    metrics.prompt_chars = len("\n".join(render_selected(result)))
