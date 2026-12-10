"""个人归档 v2 的正本字段和范围。"""

from src.infrastructure.persistence.transfer_business import JSON_FIELDS, TABLES, business_fields, ordered_parents

from ._schema import _rows, _unique, read_json, require, string, timestamp
from ._schema import validate_payload as validate_v1

CHAT = ("chat_rounds", "chat_maintenance", "call_sessions", "call_maintenance")
MEMORY = ("memory_objects", "memory_acceptances", "dynamic_posts", "dynamic_comments", "memory_maintenance")
OBJECT = (
    "id kind source_namespace source_record_id owner_character_id subject_user_id visibility occurred_at created_at"
)
ACCEPTANCE = "id owner_character_id source_namespace source_record_id input_kind object_id input_hash created_at"
CONTENT = (
    "id object_id acceptance_id content_kind position owner_character_id subject_user_id visibility content "
    "material_map reply_to_content_id occurred_at created_at"
)
PERSONAL = {"user_private", "user_character_private"}
PROTECTED = {
    "public_term_aliases",
    "public_aliases",
    "public_aliases_file",
    "public_term_aliases.json",
    "index_state",
    "index_config_hash",
    "term_counts",
    "token_count",
    "embedding",
    "embeddings",
    "chunk_id",
}


def check_protected(document):
    if isinstance(document, dict):
        require(not PROTECTED.intersection(document), "Archive cannot contain administrator public aliases")
        document = document.values()
    elif not isinstance(document, list):
        return
    for value in document:
        check_protected(value)


def _canonical_rows(payload, key, columns):
    rows = _rows(payload, key)
    for row in rows:
        require(set(row) == set(columns.split()), f"Invalid fields in {key}")
        for name in ("id", "owner_character_id", "created_at"):
            string(row[name], name, empty=False)
        timestamp(row["created_at"], "created_at")
        if "visibility" in row:
            require(row["visibility"] in PERSONAL, "Archive cannot write public or character-private memory")
            require(row["subject_user_id"] == payload["source_user_id"], "Archive memory owner mismatch")
            timestamp(row["occurred_at"], "occurred_at", nullable=True)
    _unique(rows, "id", key)
    return {row["id"]: row for row in rows}


def _materials(row):
    items = row["material_map"]
    require(isinstance(items, list), "Invalid ordered memory materials")
    previous = -1
    for item in items:
        require(isinstance(item, dict), "Invalid memory material")
        for key in ("source_namespace", "source_record_id"):
            string(item[key], key, empty=False)
        start, end, position = (item[key] for key in ("start", "end", "position"))
        require(
            all(type(value) is int for value in (start, end, position))
            and position > previous
            and 0 <= start < end <= len(row["content"]),
            "Invalid memory material bounds",
        )
        previous = position


def _validate_content(row, objects, acceptances, contents):
    obj, acc = objects.get(row["object_id"]), acceptances.get(row["acceptance_id"])
    require(obj is not None and acc is not None and acc["object_id"] == obj["id"], "Missing memory endpoint")
    for key in ("owner_character_id", "subject_user_id"):
        require(row[key] == obj[key], "Memory content ownership differs from object")
    require(
        row["visibility"] == obj["visibility"]
        or (
            obj["kind"] == "dynamic_thread"
            and row["content_kind"] == "comment"
            and row["visibility"] == "user_character_private"
        ),
        "Memory content visibility differs from object",
    )
    string(row["content"], "memory content", empty=False)
    string(row["content_kind"], "content_kind", empty=False)
    require(type(row["position"]) is int and row["position"] >= 0, "Invalid memory content position")
    parent = row["reply_to_content_id"]
    require((row["content_kind"] == "comment") == (parent is not None), "Invalid memory reply")
    if parent is not None:
        require(
            parent != row["id"] and parent in contents and contents[parent]["object_id"] == obj["id"],
            "Missing or unrelated memory reply endpoint",
        )
    _materials(row)


def _check_scope(payload):
    if payload["scope"] == "chat":
        require(not any(payload[key] for key in (*MEMORY, "memories", "profile")), "Unexpected memory data")
    if payload["scope"] == "memory":
        require(not any(payload[key] for key in (*CHAT, "conversations", "contexts")), "Unexpected chat data")


def validate_payload(payload):
    if not isinstance(payload, dict) or payload.get("version") != 2:
        payload = validate_v1(payload)
        check_protected(payload)
        for row in payload["memories"]:
            require(
                row["visibility"] in {"private", *PERSONAL}, "Archive cannot write public or character-private memory"
            )
            require(row["memory_type"] != "song_knowledge", "Archive cannot write public songs")
        return payload
    require(type(payload["version"]) is int, "Unsupported archive version")
    common = {
        "format",
        "version",
        "scope",
        "source_user_id",
        "source_format",
        "exported_at",
        "conversations",
        "memories",
        "contexts",
        "profile",
        "media",
        "warnings",
    }
    legacy_view = {**payload, "version": 1, "memories": []}
    validate_v1(legacy_view)
    check_protected(payload)
    require(not (set(payload) - common - set(CHAT) - set(MEMORY)), "Unexpected v2 archive field")
    objects = _canonical_rows(payload, "memory_objects", OBJECT)
    acceptances = _canonical_rows(payload, "memory_acceptances", ACCEPTANCE)
    contents = _canonical_rows(payload, "memories", CONTENT)
    _validate_graph(objects, acceptances, contents)
    _validate_business(payload)
    _validate_dynamic_graph(payload, objects, acceptances, contents)
    _check_scope(payload)
    return payload


def _validate_business(payload):
    for key, (model, identity, owner) in TABLES.items():
        rows = _rows(payload, key)
        for row in rows:
            if key == "dynamic_posts":
                row.setdefault("image_refs", None)  # 兼容早期 v2 导出的无图记录。
            require(set(row) == business_fields(key), f"Invalid business fields: {key}")
            require(row[owner] == payload["source_user_id"], f"Business owner mismatch: {key}")
            string(row[identity], identity, empty=False)
            if key == "dynamic_posts":
                require(row["visibility"] == "private", "Archive cannot write public dynamics")
                dynamic_image_ids(row)
            for field in JSON_FIELDS.get(model, ()):
                if row[field] is not None:
                    check_protected(read_json(row[field]))
        _unique(rows, identity, key)


def _validate_graph(objects, acceptances, contents):
    for row in (*objects.values(), *acceptances.values()):
        for key in ("source_namespace", "source_record_id"):
            string(row[key], key, empty=False)
        require(row["source_namespace"] not in {"song", "song_knowledge"}, "Archive cannot write public songs")
    for row in objects.values():
        require(row["kind"] != "song", "Archive cannot write public songs")
    for acc in acceptances.values():
        obj = objects.get(acc["object_id"])
        require(obj and acc["owner_character_id"] == obj["owner_character_id"], "Invalid memory acceptance owner")
        string(acc["input_hash"], "input_hash", empty=False)
        require(acc["input_kind"] != "song", "Archive cannot write public songs")
    for row in contents.values():
        _validate_content(row, objects, acceptances, contents)
    for rows in (objects, acceptances):
        references = {(r["owner_character_id"], r["source_namespace"], r["source_record_id"]) for r in rows.values()}
        require(len(references) == len(rows), "Duplicate memory source")
    positions = {(row["acceptance_id"], row["position"]) for row in contents.values()}
    require(len(positions) == len(contents), "Duplicate memory content position")
    ordered_parents(contents.values(), "id", "reply_to_content_id")


def _validate_dynamic_graph(payload, objects, acceptances, contents):
    posts = {r["id"]: r for r in payload["dynamic_posts"]}
    comments = {r["id"]: r for r in payload["dynamic_comments"]}
    for row in contents.values():
        obj = objects[row["object_id"]]
        if obj["kind"] == "dynamic_thread":
            _validate_dynamic_node(row, obj, acceptances[row["acceptance_id"]], contents, posts, comments)


def _validate_dynamic_node(row, obj, acceptance, contents, posts, comments):
    root = obj["source_record_id"]
    require(obj["source_namespace"] == "dynamic_post" and root in posts, "Missing private dynamic root")
    group = {"post": ("dynamic_post", posts), "comment": ("dynamic_comment", comments)}
    require(row["content_kind"] in group and len(row["material_map"]) == 1, "Invalid dynamic memory material")
    namespace, records = group[row["content_kind"]]
    identity = acceptance["source_record_id"]
    material = row["material_map"][0]
    require(
        acceptance["source_namespace"] == material["source_namespace"] == namespace
        and identity == material["source_record_id"]
        and identity in records,
        "Missing dynamic material source",
    )
    if namespace == "dynamic_post":
        require(identity == root, "Unrelated dynamic root")
        return
    parent = contents[row["reply_to_content_id"]]["material_map"][0]["source_record_id"]
    require(
        records[identity]["dynamic_id"] == root and parent == (records[identity]["parent_comment_id"] or root),
        "Dynamic memory reply differs from business parent",
    )


def apply_v2_scope(payload, effective, *, narrowed):
    if effective == "chat":
        payload.update({key: [] for key in MEMORY})
    if effective == "memory":
        payload.update({key: [] for key in CHAT})
    if narrowed:
        ids = {row.get("meta_data", {}).get("media_id") for row in payload["conversations"]} | {
            identity for row in payload["dynamic_posts"] for identity in dynamic_image_ids(row)
        }
        payload["media"] = [row for row in payload["media"] if row["id"] in ids]


def dynamic_image_ids(row):
    value = row["image_refs"]
    if value is None:
        return []
    require(isinstance(value, str), "Invalid private dynamic image references")
    ids = read_json(value)
    require(isinstance(ids, list), "Invalid private dynamic image references")
    for identity in ids:
        string(identity, "private dynamic image ID", empty=False)
    return ids
