"""个人归档中的轮次、维护状态、通话账本和私有动态。"""

import json

from sqlalchemy import DateTime

from .database.sql_database import (
    CallMaintenanceBatch,
    CallSession,
    ChatRound,
    CognitiveMaintenanceBatch,
    DynamicComment,
    DynamicPost,
    MemoryEventBatch,
)

TABLES = {
    "chat_rounds": (ChatRound, "round_id", "user_id"),
    "chat_maintenance": (CognitiveMaintenanceBatch, "maintenance_id", "user_id"),
    "call_sessions": (CallSession, "call_id", "user_id"),
    "call_maintenance": (CallMaintenanceBatch, "maintenance_id", "user_id"),
    "dynamic_posts": (DynamicPost, "id", "owner_user_id"),
    "dynamic_comments": (DynamicComment, "id", "owner_user_id"),
    "memory_maintenance": (MemoryEventBatch, "identity", "subject_user_id"),
}
EXCLUDED = {
    "dynamic_posts": {"memory_error", "reply_error"},
    "dynamic_comments": {"memory_error", "reply_error"},
    "call_sessions": {"client_request_id"},
}
TERMINAL_CALL_STATES = {"ended", "failed", "declined"}
JSON_FIELDS = {
    ChatRound: ("materials_json",),
    CognitiveMaintenanceBatch: (
        "covered_entry_ids",
        "maintained_entry_ids",
        "compaction_covered_entry_ids",
        "candidates",
    ),
    CallMaintenanceBatch: ("candidates",),
    DynamicPost: ("image_refs",),
    MemoryEventBatch: ("candidates", "envelope"),
}


def business_fields(key):
    return set(TABLES[key][0].__table__.columns.keys()) - EXCLUDED.get(key, set())


def business_snapshot(db, user_id, scope, row_dict):
    rows = {key: [] for key in TABLES}
    if scope in {"chat", "all"}:
        for key in ("chat_rounds", "chat_maintenance", "call_sessions", "call_maintenance"):
            model, identity, owner = TABLES[key]
            query = db.query(model).filter_by(**{owner: user_id})
            if key == "call_sessions":
                query = query.filter(CallSession.state.in_(TERMINAL_CALL_STATES))
            rows[key] = [row_dict(row, exclude=EXCLUDED.get(key, ())) for row in query.order_by(identity)]
        calls = {row["call_id"] for row in rows["call_sessions"]}
        rows["call_maintenance"] = [row for row in rows["call_maintenance"] if row["call_id"] in calls]
    if scope in {"memory", "all"}:
        rows.update(_memory_business(db, user_id, row_dict))
    return rows


def _memory_business(db, user_id, row_dict):
    posts = db.query(DynamicPost).filter_by(owner_user_id=user_id, visibility="private").order_by(DynamicPost.id)
    roots = {row.id: row_dict(row, exclude=EXCLUDED["dynamic_posts"]) for row in posts}
    comments = db.query(DynamicComment).filter_by(owner_user_id=user_id).order_by(DynamicComment.id)
    events = db.query(MemoryEventBatch).filter(
        MemoryEventBatch.subject_user_id == user_id,
        ~MemoryEventBatch.identity.startswith("data-transfer-commit:"),
    )
    return {
        "dynamic_posts": list(roots.values()),
        "dynamic_comments": [
            row_dict(row, exclude=EXCLUDED["dynamic_comments"]) for row in comments if row.dynamic_id in roots
        ],
        "memory_maintenance": [row_dict(row) for row in events.order_by(MemoryEventBatch.identity)],
    }


def ordered_parents(rows, identity, parent):
    """先处理父项，并拒绝循环和缺失端点。"""
    ordered, done = [], set()
    by_id = {row[identity]: row for row in rows}
    for key in by_id:
        chain, seen = [], set()
        while key is not None and key not in done:
            if key in seen or key not in by_id:
                raise ValueError("TRANSFER_INVALID_PARENT_CHAIN")
            seen.add(key)
            row = by_id[key]
            chain.append(row)
            key = row[parent]
        ordered.extend(reversed(chain))
        done.update(seen)
    return ordered


def apply_business(db, payload, parse_time, row_dict):
    for key, (model, identity, _) in TABLES.items():
        rows = payload[key]
        if key == "dynamic_comments":
            rows = ordered_parents(rows, "id", "parent_comment_id")
        for row in rows:
            _apply_row(db, model, identity, row, parse_time, row_dict, EXCLUDED.get(key, ()), payload["scope"])


def _apply_row(db, model, identity, row, parse_time, row_dict, excluded, scope):
    existing = db.get(model, row[identity])
    values = dict(row)
    for column in model.__table__.columns:
        if column.name in values and isinstance(column.type, DateTime):
            values[column.name] = parse_time(values[column.name])
    if model is CallSession:
        values["client_request_id"] = row["call_id"]
    if existing is None:
        db.add(model(**values))
        db.flush()
    elif not _same_business_row(model, row_dict(existing, exclude=excluded), row, scope):
        raise ValueError("TRANSFER_BUSINESS_IDENTITY_CONFLICT")


def _same_business_row(model, current, incoming, scope):
    for field in JSON_FIELDS.get(model, ()):
        current[field] = json.loads(current[field] or "[]")
    incoming = {**incoming, **{field: json.loads(incoming[field] or "[]") for field in JSON_FIELDS.get(model, ())}}
    if (
        model is ChatRound
        and scope == "chat"
        and (current["memory_write_state"], incoming["memory_write_state"]) == ("pending", "written")
    ):
        incoming["memory_write_state"] = "pending"
    return current == incoming
