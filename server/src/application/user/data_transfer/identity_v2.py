"""两遍恢复归档中的业务身份及正式记忆关系。"""

import json
from datetime import datetime

from src.infrastructure.data_transfer._v2 import check_protected
from src.infrastructure.persistence.memory.batches import batch_identity
from src.infrastructure.persistence.transfer_business import (
    TABLES,
    TERMINAL_CALL_STATES,
    business_fields,
    ordered_parents,
)
from src.infrastructure.persistence.user_data_transfer import dump_json, stable_id

MEMORY_KEYS = {"memory_objects": "object", "memory_acceptances": "acceptance", "memories": "memory"}
SOURCES = {
    "chat_round": "chat_rounds",
    "chat_message": "conversation",
    "dynamic_post": "dynamic_posts",
    "dynamic_comment": "dynamic_comments",
    "call": "call",
    "call_session": "call",
    "call_summary": "conversation",
}


def bind_v2(payload, source, maps, characters, map_metadata, scope):
    for key, (_, identity, owner) in TABLES.items():
        _collect(payload, key, identity, owner, source, maps, characters)
    maps["call"].update(maps["call_sessions"])
    _collect_memory_ids(payload, source, maps)
    _bind_business(payload, maps, map_metadata, scope)
    _bind_memory(payload, source, maps, characters)


def _collect_memory_ids(payload, source, maps):
    user = maps["user"]
    for key, kind in MEMORY_KEYS.items():
        target = maps[kind] = {}
        for row in payload[key]:
            if source == user or kind == "memory":
                target[row["id"]] = stable_id(kind, user, source, row["id"])
            else:
                ref = _source_id(row, source, maps)
                obj, acc = batch_identity(row["owner_character_id"], row["source_namespace"], ref)
                target[row["id"]] = obj if kind == "object" else acc


def _collect(payload, key, identity, owner, source, maps, characters):
    bucket = maps[key] = {}
    for row in payload[key]:
        if set(row) != business_fields(key) or row[owner] != source:
            raise ValueError(f"INVALID_ARCHIVE_OWNERSHIP_OR_FIELDS: {key}")
        if "character_id" in row and row["character_id"] not in characters:
            raise ValueError("CHARACTER_NOT_ENABLED")
        value = row[identity]
        if not isinstance(value, str) or not value or value in bucket:
            raise ValueError(f"INVALID_OR_DUPLICATE_IDENTITY: {key}")
        bucket[value] = maps.get("call", {}).get(value) if key == "call_sessions" else None
        bucket[value] = bucket[value] or stable_id(key, maps["user"], source, value)
    if key == "chat_rounds":
        _collect_round_messages(payload[key], source, maps)


def _collect_round_messages(rows, source, maps):
    for row in rows:
        for item in json.loads(row["materials_json"]):
            identity = item["message_id"]
            if not isinstance(identity, str) or not identity:
                raise ValueError("INVALID_ROUND_MESSAGE")
            maps["conversation"].setdefault(identity, stable_id("conversation", maps["user"], source, identity))


def _ref(maps, kind, identity):
    if identity is None:
        return None
    if identity not in maps[kind]:
        raise ValueError(f"TRANSFER_REFERENCE_OUTSIDE_ARCHIVE: {kind}")
    return maps[kind][identity]


def _bind_business(payload, maps, map_metadata, scope):
    posts = {row["id"]: row for row in payload["dynamic_posts"]}
    comments = {row["id"]: row["dynamic_id"] for row in payload["dynamic_comments"]}
    stored = {row["acceptance_id"] for row in payload["memories"]}
    accepted = {
        (row["owner_character_id"], row["source_namespace"], row["source_record_id"])
        for row in payload["memory_acceptances"]
        if row["id"] in stored
    }
    dynamic_sources = {(namespace, identity) for _, namespace, identity in accepted}
    ordered_parents(payload["dynamic_comments"], "id", "parent_comment_id")
    for key, (_, identity, owner) in TABLES.items():
        for row in payload[key]:
            if key in {"dynamic_posts", "dynamic_comments"}:
                _bind_dynamic(key, row, posts, comments, maps)
                if (key[:-1], row[identity]) in dynamic_sources and row["memory_status"] in {"pending", "failed"}:
                    row["memory_status"] = "written"
            elif key == "chat_rounds":
                _bind_round(row, maps, payload["source_user_id"], payload["scope"] == scope == "all", accepted)
            else:
                _bind_maintenance(key, row, maps, map_metadata)
            row[identity] = maps[key][row[identity]]
            row[owner] = maps["user"]


def _bind_round(row, maps, source, restore_pending, accepted):
    items = json.loads(row["materials_json"])
    if row["kind"] not in {"chat_round", "proactive"} or row["status"] not in {"open", "completed", "interrupted"}:
        raise ValueError("INVALID_ARCHIVED_ROUND")
    state = _round_write_state(row, items, restore_pending, accepted)
    originals = set()
    for item in items:
        expected = {"user": source, "character": row["character_id"]}.get(item["speaker"])
        if expected is None or item["speaker_id"] != expected or item["message_id"] in originals:
            raise ValueError("INVALID_ARCHIVED_ROUND_AUTHOR")
        originals.add(item["message_id"])
        datetime.fromisoformat(item["occurred_at"])
        item["message_id"] = _ref(maps, "conversation", item["message_id"])
        if item["speaker"] == "user":
            item["speaker_id"] = maps["user"]
    row["materials_json"] = dump_json(items)
    row["status"] = "interrupted" if row["status"] == "open" else row["status"]
    row["memory_write_state"] = state


def _round_write_state(row, items, restore_pending, accepted):
    if not items:
        return "skipped"
    source = (
        ("chat_round", row["round_id"]) if row["kind"] == "chat_round" else ("chat_message", items[0]["message_id"])
    )
    if (
        restore_pending
        and row["status"] in {"completed", "interrupted"}
        and row["memory_write_state"] == "pending"
        and (row["character_id"], *source) not in accepted
    ):
        return "pending"
    return "written"


def _bind_dynamic(key, row, posts, comments, maps):
    if row["author_type"] == "user":
        if row["author_id"] != row["owner_user_id"]:
            raise ValueError("INVALID_DYNAMIC_AUTHOR")
        row["author_id"] = maps["user"]
    if key == "dynamic_posts":
        if row["visibility"] != "private":
            raise ValueError("Archive cannot write public dynamics")
        if row["source_id"] is not None:
            row["source_id"] = stable_id("dynamic_origin", maps["user"], row["owner_user_id"], row["source_id"])
        if row["image_refs"] is not None:
            row["image_refs"] = dump_json([_ref(maps, "media", identity) for identity in json.loads(row["image_refs"])])
    else:
        root, parent = row["dynamic_id"], row["parent_comment_id"]
        if root not in posts or (parent is not None and comments[parent] != root):
            raise ValueError("INVALID_DYNAMIC_PARENT")
        row["dynamic_id"] = _ref(maps, "dynamic_posts", root)
        row["parent_comment_id"] = _ref(maps, "dynamic_comments", parent)


def _bind_maintenance(key, row, maps, map_metadata):
    if key == "call_sessions":
        if row["state"] not in TERMINAL_CALL_STATES:
            raise ValueError("Archive cannot restore an active call")
        row["conversation_id"] = _ref(maps, "conversation", row["conversation_id"])
    if key == "call_maintenance":
        row["call_id"] = _ref(maps, "call_sessions", row["call_id"])
    if key == "chat_maintenance":
        _bind_chat_maintenance(row, maps)
    if key == "memory_maintenance" and row["identity"].startswith("data-transfer-commit:"):
        raise ValueError("Archive cannot write transfer receipts")
    for field in ("candidates", "envelope"):
        if field in row:
            value = json.loads(row[field])
            check_protected(value)
            row[field] = dump_json(map_metadata(value, maps))


def _bind_chat_maintenance(row, maps):
    for field in ("previous_entry_id", "target_entry_id"):
        row[field] = _ref(maps, "conversation", row[field])
    if row["previous_entry_id"] is not None:
        row["previous_progress_key"] = row["previous_entry_id"]
    for field in ("covered_entry_ids", "maintained_entry_ids", "compaction_covered_entry_ids"):
        row[field] = dump_json([_ref(maps, "conversation", item) for item in json.loads(row[field])])


def _source_id(row, source_user, maps):
    namespace, identity = row["source_namespace"], row["source_record_id"]
    kind = SOURCES.get(namespace)
    if kind in {"dynamic_posts", "dynamic_comments"}:
        return _ref(maps, kind, identity)
    mapped = maps.get(kind, {}).get(identity)
    fallback_kind = kind or f"source:{namespace}"
    return mapped or stable_id(fallback_kind, maps["user"], source_user, identity)


def _bind_memory(payload, source, maps, characters):
    ordered_parents(payload["memories"], "id", "reply_to_content_id")
    for key, kind in MEMORY_KEYS.items():
        for row in payload[key]:
            if row["owner_character_id"] not in characters:
                raise ValueError("CHARACTER_NOT_ENABLED")
            row["id"] = _ref(maps, kind, row["id"])
            if "subject_user_id" in row:
                row["subject_user_id"] = maps["user"]
            if "object_id" in row:
                row["object_id"] = _ref(maps, "object", row["object_id"])
            if "source_namespace" in row:
                row["source_record_id"] = _source_id(row, source, maps)
            if key == "memories":
                _bind_content(row, source, maps)


def _bind_content(row, source, maps):
    row["acceptance_id"] = _ref(maps, "acceptance", row["acceptance_id"])
    row["reply_to_content_id"] = _ref(maps, "memory", row["reply_to_content_id"])
    for item in row["material_map"]:
        item["source_record_id"] = _source_id(item, source, maps)
        if item.get("speaker") == "user":
            if item.get("speaker_id") != source:
                raise ValueError("INVALID_MEMORY_MATERIAL_AUTHOR")
            item["speaker_id"] = maps["user"]
        if item.get("report_id") is not None:
            item["report_id"] = stable_id("source:citywalk_report", maps["user"], source, item["report_id"])
