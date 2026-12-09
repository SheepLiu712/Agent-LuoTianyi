"""复核已召回材料，按回复任务重排并分配预算。"""

import json
from dataclasses import asdict, replace

from src.infrastructure.models.rerank import RerankModule, RerankResponse
from src.infrastructure.persistence.memory.records import ContentRow, ObjectRow
from src.infrastructure.persistence.memory.store import MemoryStore

from ._dynamic import dynamic_allowed, dynamic_order
from ._input import identifier, material, source
from ._presentation import MemorySearchConfig, candidate, citywalk_order
from ._query import ALL_SCOPES, visible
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
    if not isinstance(context.user_profile, str):
        raise TypeError("user_profile must be a string")
    if not isinstance(context.recent_materials, tuple) or not isinstance(context.present_source_refs, tuple):
        raise TypeError("recent_materials and present_source_refs must be tuples")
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
    permitted_ids: set[str],
) -> tuple[tuple[SelectedMemory, ...], list[ExcludedMemory]]:
    grouped: dict[MemoryNodeRef, list[tuple[tuple, MemoryCandidate]]] = {}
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
        if ref.node_id not in permitted_ids:
            excluded.append(ExcludedMemory(ref, "access_revoked"))
            continue
        duplicates = by_content.setdefault(ref, [])
        if duplicates:
            excluded.append(ExcludedMemory(ref, "duplicate"))
        duplicates.append(item)
    for ref, supplied in by_content.items():
        row = contents[ref.node_id]
        obj = objects[row["object_id"]]
        stored = candidate(row, obj)
        kept = _merge_supplied(supplied, stored, row, present)
        if not kept.materials:
            excluded.append(ExcludedMemory(ref, "already_in_context"))
            continue
        order = selection_order(obj, row)
        grouped.setdefault(stored.object.ref, []).append((order, kept))
    return tuple(_merge(group) for group in grouped.values()), excluded


def selection_order(obj, row):
    if obj["kind"] == "citywalk":
        return citywalk_order(row)
    if obj["kind"] == "dynamic_thread":
        return dynamic_order(row)
    return row["position"], row["id"]


def _merge(group: list[tuple[tuple, MemoryCandidate]]) -> SelectedMemory:
    group.sort(key=lambda entry: entry[0])
    return SelectedMemory(
        group[0][1].object,
        tuple(entry for _, item in group for entry in item.materials),
        any(item.truncated for _, item in group),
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
    units: tuple[SelectedMemory, ...],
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
        if len(selected) < budget.max_items:
            size = _count([*selected, unit], source_truncated, config)
            if size <= budget.max_tokens:
                selected.append(unit)
                count = size
                continue
        excluded.extend(ExcludedMemory(ref, "budget") for ref in _content_refs(unit))
    ranked = {hit.index for hit in hits}
    for index, unit in enumerate(units):
        if index not in ranked:
            excluded.extend(ExcludedMemory(ref, "irrelevant") for ref in _content_refs(unit))
    return SelectedMemories(tuple(selected), tuple(excluded), count, source_truncated)


def _content_refs(unit: SelectedMemory) -> tuple[MemoryNodeRef, ...]:
    return tuple(dict.fromkeys(entry.content_ref for entry in unit.materials))


async def selection_permissions(reader, access, items, objects, contents):
    requested = {item.materials[0].content_ref.node_id for item in items}
    nodes = {key: contents[key] for key in requested if key in contents and contents[key]["object_id"] in objects}
    visible_nodes = {
        key: row
        for key, row in nodes.items()
        if visible(row, access, ALL_SCOPES) and visible(objects[row["object_id"]], access, ALL_SCOPES)
    }
    return await dynamic_allowed(reader, access, objects, visible_nodes)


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
    if not items:
        return SelectedMemories((), (), 0, source_truncated)
    present = {(ref.namespace, ref.record_id) for ref in context.present_source_refs}
    snapshot = await store.snapshot()
    objects = {row["id"]: row for row in snapshot.objects}
    contents = {row["id"]: row for row in snapshot.contents}
    permitted_ids = await selection_permissions(dynamic_permissions, access, items, objects, contents)
    units, excluded = _group(items, objects, contents, present, permitted_ids)
    if not units:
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
    texts = tuple(_json([{"speaker": entry.speaker, "text": entry.text} for entry in unit.materials]) for unit in units)
    if sum(_token_count(part, config) for part in (query, *texts)) > config.max_rerank_input_tokens:
        raise ValueError("assembled rerank input exceeds max_rerank_input_tokens")
    hits = await reranker.rerank(query, texts)
    return _apply_budget(units, hits, excluded, source_truncated, budget, config)
