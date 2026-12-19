"""恢复旧正本和稳定身份的向量／更新记录。"""

from collections import defaultdict

from .mapping import instant, legacy_batch, material, node_target, ownership, require, text_present, timestamp
from .sources import decoded
from .structured import map_walk_vector, walk_vector_owner

KINDS = {
    "user_profile",
    "user_fact",
    "interaction_event",
    "agent_life",
    "world_event",
    "diary_source",
    "public_diary",
    "song_knowledge",
    "character_setting",
}
OPERATIONS = {
    "v_add": "add",
    "add": "add",
    "v_update": "update",
    "update": "update",
    "v_delete": "delete",
    "delete": "delete",
    "write_user_memory": "add",
    "write_event_memory": "add",
}


def legacy_fact(plan, kind, source_id, row, user_ids, verified):
    metadata = decoded(row.get("meta_data"), {})
    owner = row.get("owner_character_id") or metadata.get("owner_character_id") or metadata.get("character_id")
    subject = row.get("subject_user_id") or row.get("user_id") or metadata.get("user_id")
    visibility = row.get("visibility") or metadata.get("visibility") or "private"
    if verified:
        owner, subject, visibility = verified, None, "character_private"
    owner, subject, visibility = ownership(owner, subject, visibility, user_ids)
    when = timestamp(row.get("happened_at") or row.get("occurred_at") or row.get("created_at"))
    namespace, record_id = reference(row, metadata, source_id)
    text = row.get("content")
    item = material(namespace, record_id, text, when)
    original_type = row.get("memory_type") or metadata.get("memory_type") or row.get("type")
    item.update(
        legacy_type=original_type, legacy_source=row.get("source") or metadata.get("source"), legacy_record_id=source_id
    )
    content_kind = {"user_memory": "user_fact", "event_memory": "interaction_event"}.get(original_type, original_type)
    if content_kind not in KINDS:
        content_kind = "statement"
    batch_namespace, batch_source = (
        ("accepted_fact", source_id) if metadata.get("candidate_index") is not None else (namespace, record_id)
    )
    batch = legacy_batch(
        owner=owner,
        subject=subject,
        visibility=visibility,
        kind="accepted_fact",
        namespace=batch_namespace,
        source_id=batch_source,
        row=row,
        entries=[(content_kind, text, [item])],
        occurred_at=when,
    )
    batch.nodes[0]["id"] = source_id if kind != "legacy_vector" else f"vector_store:{source_id}"
    target = plan.add(batch)
    if kind != "effective_memory_records":
        plan.disposition(kind, source_id, row, "migrated_fact", target=target, owner=owner, subject=subject)
    return node_target(batch.nodes[0])


def reference(row, metadata, source_id):
    ref = decoded(metadata.get("source_ref"), {})
    if ref.get("namespace") and ref.get("record_id"):
        return ref["namespace"], ref["record_id"]
    source = row.get("source") or metadata.get("source")
    record_id = metadata.get("source_id") or metadata.get("source_record_id")
    return (source, record_id) if text_present(source) and text_present(record_id) else ("legacy_memory", source_id)


def character_claims(plan, config, mapping, vectors):
    configured = config.get("legacy_character_memory_ids", {})
    verified = mapping.get("legacy_character_memory_ids", {})
    claims = {}
    for owner, records in configured.items():
        for record in records:
            evidence = verified.get(record, {})
            if evidence.get("character_id") == owner and text_present(evidence.get("evidence")):
                if record in claims and claims[record] != owner:
                    plan.issue("legacy_character_memory_ids", record, "unknown_ownership", "同一旧记录存在多个角色归属")
                claims[record] = owner
            else:
                plan.issue(
                    "legacy_character_memory_ids",
                    record,
                    "unknown_ownership",
                    "旧角色私有记录缺少人工证据",
                    owner=owner,
                )
    for vector in vectors:
        identity = vector["id"]
        evidence = verified.get(identity, {})
        if is_walk_vector(vector) and text_present(evidence.get("evidence")):
            owner = evidence.get("character_id")
            if text_present(owner):
                claims.setdefault(identity, owner)
    return claims


def command_groups(plan, updates):
    grouped = defaultdict(list)

    def handle(source_id, row):
        command = decoded(row.get("update_command"), {})
        if command.get("type") in ("write_user_memory", "write_event_memory") and not command.get("uuid"):
            plan.disposition("memory_update_records", source_id, row, "journal_without_record_identity")
            return
        operation = OPERATIONS.get(command.get("type"))
        identity = command.get("uuid") or (source_id if operation == "add" else None)
        require(operation and text_present(identity), "unknown_update", "旧维护命令缺少已知操作或稳定原身份")
        require(timestamp(row.get("created_at")), "unknown_update", "旧命令缺少时间，无法确定有效版本")
        grouped[identity].append((row, command, operation))

    plan.map_rows("memory_update_records", updates, lambda r: r.get("update_cmd_uuid"), handle)
    return grouped


def resolve_history(identity, base, commands):
    ordered = sorted(commands, key=lambda item: instant(item[0]["created_at"]))
    if not ordered:
        return base, []
    times = [instant(row["created_at"]) for row, _, _ in ordered]
    require(len(times) == len(set(times)), "ambiguous_version", "同一原身份存在时间相同的更新", record_id=identity)
    owners = {row.get("user_id") for row, _, _ in ordered}
    owners.update([base["user_id"]] if base and base.get("user_id") else [])
    require(len(owners) == 1 and None not in owners, "unknown_ownership", "历史命令的用户归属冲突", record_id=identity)
    row, command, operation = ordered[-1]
    metadata = {**decoded((base or {}).get("meta_data"), {}), **decoded(command.get("meta_data"), {})}
    for field in ("character_id", "owner_character_id", "visibility"):
        if field in command:
            metadata[field] = command[field]
    effective = (
        None
        if operation == "delete"
        else {
            **(base or {}),
            "uuid": identity,
            "user_id": row["user_id"],
            "content": command.get("content"),
            "meta_data": metadata,
            "created_at": row["created_at"],
        }
    )
    return effective, ordered


def apply_user_vector_owners(plan, vectors, entries, user_ids, claims):
    """仅补齐逐条核实的旧向量角色，不改用户，也不扩大可见性。"""
    by_id = {row["id"]: row for row in vectors}
    for identity, entry in entries.items():
        vector = by_id.get(identity)
        meta = (vector or {}).get("metadata", {})
        owner = entry.get("character_id")
        subject = entry.get("user_id")
        if not (
            vector
            and identity not in claims
            and subject in user_ids
            and subject == meta.get("user_id")
            and text_present(entry.get("evidence"))
            and text_present(owner)
            and owner == plan.manifest["character_id"]
            and all(meta.get(key) in (None, owner) for key in ("owner_character_id", "character_id"))
            and meta.get("visibility", "private") in ("private", "user_private", "user_character_private")
        ):
            plan.issue("legacy_vector", identity, "unknown_ownership", "旧向量的用户、角色或私有范围与归属证据不符")
            continue
        vector["metadata"] = {**meta, "owner_character_id": owner}


def map_history(plan, tables, projection_ids, vector_rows, user_ids, claims):
    records = {row["uuid"]: row for row in tables["memory_records"]}
    original_subjects = {
        row["id"]: row.get("subject_user_id") for row in tables["agent_memory_records"] if row["id"] in claims
    }
    grouped = command_groups(plan, tables["memory_update_records"])
    handled = {}
    for identity in sorted(records.keys() | grouped.keys()):
        base, commands = records.get(identity), grouped.get(identity, [])
        try:
            vector = vector_rows.get(identity) if identity not in projection_ids else None
            handled[identity] = map_version(
                plan, identity, base, commands, projection_ids, vector, user_ids, claims, original_subjects
            )
        except (KeyError, TypeError, ValueError) as exc:
            code = getattr(exc, "code", "invalid_source")
            if base:
                plan.block("memory_records", identity, base, code, str(exc))
            for row, _, _ in commands:
                plan.block("memory_update_records", row["update_cmd_uuid"], row, code, str(exc))
    return handled


def map_version(plan, identity, base, commands, projection_ids, vector, user_ids, claims, original_subjects):
    candidate = base
    if base and vector and not commands:
        require(
            base.get("user_id") == vector.get("user_id") and base.get("content") == vector.get("content"),
            "target_conflict",
            "同一原身份的旧记录与向量正文或归属冲突",
        )
        candidate = {**base, "meta_data": {**vector["meta_data"], **decoded(base.get("meta_data"), {})}}
    effective, ordered = resolve_history(identity, candidate or vector, commands)
    target = projection_ids.get(identity)
    if target and effective is None:
        require(False, "target_conflict", "删除命令与仍有效的旧正本冲突", record_id=identity)
    reason = "linked_to_canonical" if target else "migrated_fact"
    if target and effective is not None:
        saved = plan.contents[target["content_ids"][0]]
        require(
            saved["content"] == effective["content"]
            and (
                saved["subject_user_id"] == effective["user_id"]
                or (
                    saved["subject_user_id"] is None
                    and saved["id"] in original_subjects
                    and original_subjects[saved["id"]] == claims[saved["id"]] == effective["user_id"]
                    and saved["visibility"] == "character_private"
                )
            ),
            "target_conflict",
            "旧记录与已关联正本的正文或用户不同",
        )
    if not target and effective is not None:
        target = legacy_fact(plan, "effective_memory_records", identity, effective, user_ids, claims.get(identity))
    if base:
        plan.disposition(
            "memory_records",
            identity,
            base,
            "deleted" if effective is None else ("superseded" if ordered else reason),
            target=target,
        )
    for row, _, operation in ordered:
        is_last = row is ordered[-1][0]
        disposition = ("deleted" if operation == "delete" else reason) if is_last else "superseded"
        plan.disposition("memory_update_records", row["update_cmd_uuid"], row, disposition, target=target)
    return target


def map_legacy(plan, tables, vectors, user_ids, claims, walk_reports):
    projections = {}

    def remember(identity, target):
        require(
            identity not in projections or projections[identity] == target,
            "target_conflict",
            "同一旧投影引用多个正本",
            projection_id=identity,
        )
        projections[identity] = target

    def canonical(identity, row):
        target = legacy_fact(plan, "agent_memory_records", identity, row, user_ids, claims.get(identity))
        meta = decoded(row.get("meta_data"), {})
        for key in [identity, meta.get("legacy_vector_id"), *(meta.get("legacy_vector_ids") or [])]:
            if key:
                remember(key, target)

    def chunk(identity, row):
        parent = plan.contents.get(row.get("memory_record_id"))
        require(parent, "orphan_chunk", "旧分块缺少有效正本", memory_record_id=row.get("memory_record_id"))
        target = node_target(parent)
        if row.get("embedding_id"):
            remember(row["embedding_id"], target)
        plan.disposition("memory_chunks", identity, row, "projection_rebuilt", target=target)

    plan.map_rows("agent_memory_records", tables["agent_memory_records"], lambda r: r.get("id"), canonical)
    plan.map_rows("memory_chunks", tables["memory_chunks"], lambda r: r.get("id"), chunk)
    vector_rows = {row["id"]: vector_record(row) for row in vectors}
    handled = map_history(plan, tables, projections, vector_rows, user_ids, claims)
    plan.map_rows(
        "legacy_vector",
        vectors,
        lambda r: r.get("id"),
        lambda identity, row: map_vector(plan, identity, row, projections, handled, user_ids, claims, walk_reports),
    )
    return projections


def map_vector(plan, identity, row, projections, handled, user_ids, claims, walk_reports):
    walk = is_walk_vector(row)
    owner = walk_vector_owner(row, claims.get(identity)) if walk else None
    target = projections.get(identity)
    if target or identity in handled:
        resolved = target or handled.get(identity)
        if owner and resolved:
            require(
                plan.objects[resolved["object_id"]]["owner_character_id"] == owner,
                "unknown_ownership",
                "旧漫步向量与已关联正本的角色归属冲突",
            )
        plan.disposition(
            "legacy_vector",
            identity,
            row,
            "linked_to_canonical" if target else ("superseded" if handled[identity] else "deleted"),
            target=resolved,
        )
        return
    if walk:
        map_walk_vector(plan, identity, row, owner, walk_reports)
        return
    candidate = vector_record(row)
    require(text_present(candidate["content"]), "orphan_vector", "孤立向量没有可验证正文")
    legacy_fact(
        plan,
        "legacy_vector",
        identity,
        candidate,
        user_ids,
        claims.get(identity),
    )


def is_walk_vector(row):
    meta = row.get("metadata", {})
    return (meta.get("memory_type"), meta.get("source"), meta.get("user_id")) == (
        "citywalk_memory",
        "citywalk",
        "__citywalk__",
    )


def vector_record(row):
    meta = row.get("metadata", {})
    return {
        **row,
        "content": meta.get("chroma:document"),
        "meta_data": meta,
        "user_id": meta.get("user_id"),
        "happened_at": meta.get("event_date") or meta.get("timestamp"),
    }
