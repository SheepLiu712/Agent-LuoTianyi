"""让旧个人归档复用离线迁移的原文及已接纳事实映射。"""

from .chat import map_chats
from .legacy import legacy_fact
from .mapping import MigrationPlan, stable_row, text_present
from .plan import validate_edges


def canonical_archive_rows(payload):
    owner = payload["source_user_id"]
    plan = MigrationPlan({"sources": {}})
    tables = {
        "conversations": [
            row
            for row in payload["conversations"]
            if row["type"] in {"text", "image", "sing", "call"}
            or text_present(row["meta_data"].get("transcript") or row["meta_data"].get("sound_description"))
        ],
        "chat_history_messages": [],
        "chat_rounds": [],
    }
    map_chats(plan, tables, {owner})
    projections = {}
    for row in payload["memories"]:
        projections[row["id"]] = legacy_fact(plan, "archive_v1", row["id"], row, {owner}, None)
    validate_edges(plan, payload.get("memory_edges", []), projections)
    if not plan.can_build:
        details = "; ".join(f"{issue['source_id']} ({issue['code']}): {issue['reason']}" for issue in plan.issues)
        raise ValueError(f"Cannot convert v1 archive: {details}")
    return {
        "memory_objects": list(plan.objects.values()),
        "memory_acceptances": list(plan.acceptances.values()),
        "memories": [stable_row(row) for row in plan.contents.values()],
    }
