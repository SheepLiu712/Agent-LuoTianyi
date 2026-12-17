"""读取参数与可见性规则；不依赖聊天业务记录。"""

from datetime import date, datetime
from typing import get_args
from zoneinfo import ZoneInfo

from ._input import identifier, timestamp
from .contracts import MemoryAccess, MemoryNodeRef, MemoryObjectKind, MemoryQuery


def validate_query(
    access: MemoryAccess,
    query: MemoryQuery,
    characters: frozenset[str],
    limit: int | None,
    maximum: int,
    association: str,
) -> None:
    """在任何模型调用前检查读取参数与角色范围。"""
    if not isinstance(access, MemoryAccess) or not isinstance(query, MemoryQuery):
        raise TypeError("search requires MemoryAccess and MemoryQuery")
    identifier(access.character_id, "character_id")
    identifier(access.user_id, "user_id", optional=True)
    if access.character_id not in characters:
        raise PermissionError("unknown character")
    if association not in ("none", "context", "reply", "complete_object"):
        raise ValueError("unsupported association")
    if association != "complete_object" and (type(limit) is not int or not 0 < limit <= maximum):
        raise ValueError("max_candidates must be an explicit positive integer within configured limit")
    timestamp(query.now)
    if query.now is None:
        raise ValueError("query.now is required")
    if not isinstance(query.timezone, str):
        raise TypeError("timezone must be an IANA name")
    ZoneInfo(query.timezone)
    validate_filters(access, query)
    validate_target(query)
    if association == "complete_object":
        validate_complete_object(query, limit)


def validate_target(query: MemoryQuery) -> None:
    if not isinstance(query.text, str):
        raise TypeError("query.text must be a string")
    if not query.text.strip() and all(ref is None for ref in (query.object_ref, query.song_id, query.event_id)):
        raise ValueError("text must be nonblank unless reading an explicit object")
    if query.object_ref is not None:
        if not isinstance(query.object_ref, MemoryNodeRef) or query.object_ref.node_type != "object":
            raise ValueError("object_ref must reference an object")
        identifier(query.object_ref.node_id, "object_ref.node_id")


def validate_filters(access: MemoryAccess, query: MemoryQuery) -> None:
    """过滤条件只缩小范围；日期不接受 datetime 冒充 date。"""
    for values, allowed, name in (
        (query.scopes, {"public", "character", "user"}, "scopes"),
        (query.kinds, get_args(MemoryObjectKind), "kinds"),
    ):
        if not isinstance(values, tuple) or any(not isinstance(v, str) or v not in allowed for v in values):
            raise ValueError(f"invalid {name}")
        if len(set(values)) != len(values):
            raise ValueError(f"duplicate {name}")
    if not query.scopes or ("user" in query.scopes and access.user_id is None):
        raise ValueError("scopes must be nonempty and user scope requires a user")
    identifier(query.event_id, "event_id", optional=True)
    identifier(query.song_id, "song_id", optional=True)
    if sum(target is not None for target in (query.object_ref, query.song_id, query.event_id)) > 1:
        raise ValueError("specify only one exact target")
    if any(d is not None and type(d) is not date for d in (query.date_from, query.date_to)):
        raise TypeError("date bounds must be date or None")
    if query.date_from and query.date_to and query.date_from > query.date_to:
        raise ValueError("date bounds reversed")


def validate_complete_object(query: MemoryQuery, limit: int | None) -> None:
    if (
        limit is not None
        or query.object_ref is None
        or query.text != ""
        or query.date_from is not None
        or query.date_to is not None
        or query.kinds not in ((), ("citywalk",))
    ):
        raise ValueError("complete_object requires only a citywalk object reference and max_candidates=None")


def visible(row: dict, access: MemoryAccess, scopes: tuple[str, ...]) -> bool:
    """依据正本的四种范围判断读取权限；用户共享不要求原角色相同。"""
    mode = row["visibility"]
    if mode == "public":
        return "public" in scopes
    if mode == "character_private":
        return "character" in scopes and row["owner_character_id"] == access.character_id
    if mode in ("user_private", "user_character_private"):
        return (
            "user" in scopes
            and access.user_id is not None
            and row["subject_user_id"] == access.user_id
            and (mode == "user_private" or row["owner_character_id"] == access.character_id)
        )
    raise ValueError("unknown stored visibility")


ALL_SCOPES = ("public", "character", "user")


def object_visible(obj: dict, access: MemoryAccess, scopes: tuple[str, ...]) -> bool:
    # 动态对象依赖业务库记录的当前权限。
    return obj["kind"] == "dynamic_thread" or visible(obj, access, scopes)


def content_visible(row: dict, obj: dict, access: MemoryAccess, scopes: tuple[str, ...]) -> bool:
    if obj["kind"] == "dynamic_thread" and row["content_kind"] == "post":
        return True
    return visible(row, access, scopes)


def matches(row: dict, obj: dict, query: MemoryQuery) -> bool:
    """精确对象、种类和发生日期只筛选直接候选，不裁掉同轮关联。"""
    if query.object_ref and obj["id"] != query.object_ref.node_id:
        return False
    if query.song_id is not None and (obj["kind"] != "song" or obj["source_record_id"] != query.song_id):
        return False
    if query.event_id is not None and (obj["kind"] != "citywalk" or obj["source_record_id"] != query.event_id):
        return False
    if query.kinds and obj["kind"] not in query.kinds:
        return False
    if query.date_from or query.date_to:
        if row["occurred_at"] is None:
            return False
        day = datetime.fromisoformat(row["occurred_at"]).astimezone(ZoneInfo(query.timezone)).date()
        if (query.date_from and day < query.date_from) or (query.date_to and day > query.date_to):
            return False
    return True
