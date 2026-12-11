"""构造规范正本、逐条去向及阻断证据。"""

from dataclasses import dataclass, field
from datetime import datetime, timezone

from src.infrastructure.persistence.memory.batches import assemble_batch
from src.infrastructure.persistence.memory.chunking import SONG_WINDOWS

from .sources import digest

RULE_VERSION = "memory-v1-offline-v1"
SONG_WINDOW = SONG_WINDOWS
EPOCH = "1970-01-01T00:00:00+00:00"
PRIVATE = {"private": "user_character_private", "user_memory": "user_character_private"}
MATERIAL_FIELDS = {
    "source_namespace",
    "source_record_id",
    "position",
    "speaker",
    "speaker_id",
    "occurred_at",
    "start",
    "end",
}


class MappingError(ValueError):
    def __init__(self, code, message, **related):
        super().__init__(message)
        self.code = code
        self.related = related


def require(condition, code, message, **related):
    if not condition:
        raise MappingError(code, message, **related)


def text_present(value):
    return isinstance(value, str) and bool(value.strip())


def ownership(owner, subject, visibility, user_ids):
    require(text_present(owner), "unknown_ownership", "无法核实所属角色")
    visibility = PRIVATE.get(visibility, visibility)
    restricted = visibility in ("user_private", "user_character_private")
    require(
        restricted or visibility in ("public", "character_private"),
        "unknown_ownership",
        "可见范围未知",
        visibility=visibility,
    )
    require(
        (text_present(subject) and (user_ids is None or subject in user_ids)) if restricted else subject is None,
        "unknown_ownership",
        "用户归属与可见范围不匹配",
        user_id=subject,
    )
    return owner, subject, visibility


def timestamp(value):
    if value is None:
        return None
    parsed = datetime.fromisoformat(str(value))
    return parsed.isoformat()


def instant(value):
    if value is None:
        return None
    parsed = datetime.fromisoformat(str(value))
    return parsed.astimezone(timezone.utc)


def stable_row(row):
    return {k: v for k, v in row.items() if k not in ("index_state", "index_config_hash")}


@dataclass
class MigrationPlan:
    manifest: dict
    objects: dict = field(default_factory=dict)
    acceptances: dict = field(default_factory=dict)
    contents: dict = field(default_factory=dict)
    songs: dict = field(default_factory=dict)
    issues: list = field(default_factory=list)
    dispositions: dict = field(default_factory=dict)

    def disposition(self, kind, source_id, row, reason, *, target=None, owner=None, subject=None, **related):
        key = (kind, str(source_id))
        require(key not in self.dispositions, "duplicate_source", "源记录身份重复", identity=key)
        obj = self.objects.get(target.get("object_id"), {}) if target else {}
        self.dispositions[key] = {
            "source_kind": kind,
            "source_id": str(source_id),
            "owner_character_id": owner
            or row.get("owner_character_id")
            or row.get("character_id")
            or obj.get("owner_character_id"),
            "subject_user_id": subject
            or row.get("subject_user_id")
            or row.get("user_id")
            or obj.get("subject_user_id"),
            "input_hash": digest(row),
            "rule_version": RULE_VERSION,
            "reason": reason,
            "target": target,
            "related": related,
        }

    def issue(self, kind, source_id, code, reason, *, severity="blocking", **related):
        sources = self.manifest["sources"]
        source = sources.get(source_location(kind)) or sources.get("business", {})
        self.issues.append(
            {
                "severity": severity,
                "code": code,
                "source_kind": kind,
                "source_id": str(source_id),
                "evidence": {"path": source.get("path"), "source_kind": kind, "source_id": str(source_id)},
                "reason": reason,
                "related": related,
            }
        )

    def map_rows(self, kind, records, identify, handler):
        for row in records:
            source_id = identify(row)
            try:
                require(text_present(str(source_id or "")), "unknown_identity", "缺少稳定源身份")
                handler(source_id, row)
            except MappingError as exc:
                self.block(kind, source_id, row, exc.code, str(exc), **exc.related)
            except (KeyError, TypeError, ValueError) as exc:
                self.block(kind, source_id, row, "invalid_source", str(exc))

    def block(self, kind, source_id, row, code, reason, **related):
        self.issue(kind, source_id, code, reason, **related)
        if (kind, str(source_id)) not in self.dispositions:
            self.disposition(kind, source_id, row, "blocked", **related)

    @property
    def can_build(self):
        return all(item["severity"] != "blocking" for item in self.issues)

    def add(self, batch):
        obj, accept, nodes = batch.obj, batch.acceptance, batch.nodes
        if obj is not None:
            ignored = ("occurred_at", "created_at") if obj["kind"] == "citywalk" else ("created_at",)
            compare_row(self.objects.get(obj["id"]), obj, ignored)
        compare_row(self.acceptances.get(accept["id"]), accept, ("created_at",))
        for node in nodes:
            compare_content(self.contents.get(node["id"]), node, accept["input_kind"])
        if obj is not None:
            self.objects.setdefault(obj["id"], obj)
        self.acceptances.setdefault(accept["id"], accept)
        for node in nodes:
            self.contents.setdefault(node["id"], node)
        return batch_target(accept, nodes)


def source_location(kind):
    if kind.startswith("existing.") or kind == "memory":
        return "memory"
    return {
        "songs": "songs",
        "legacy_vector": "legacy_index",
        "config": "config",
        "citywalk_reports": "citywalk",
        "legacy_character_memory_ids": "mapping",
    }.get(kind, "business")


def compare_content(saved, expected, kind):
    if saved and kind == "citywalk" and saved["acceptance_id"] != expected["acceptance_id"]:
        ignored = ("created_at", "acceptance_id", "position", "material_map")
    else:
        ignored = ("created_at",)
    compare_row(saved, expected, ignored)


def compare_row(saved, expected, ignored=()):
    if saved is None:
        return
    values = {k: v for k, v in stable_row(expected).items() if k not in ignored}
    require(
        all(saved.get(k) == v for k, v in values.items()),
        "target_conflict",
        "相同目标身份对应不同材料或归属",
        target_id=expected["id"],
    )


def batch_target(acceptance, nodes):
    return {
        "object_id": acceptance["object_id"],
        "acceptance_id": acceptance["id"],
        "content_ids": [node["id"] for node in nodes],
    }


def node_target(node):
    return {"object_id": node["object_id"], "acceptance_id": node["acceptance_id"], "content_ids": [node["id"]]}


def material(namespace, source_id, text, occurred_at, *, speaker=None, speaker_id=None, position=0):
    require(text_present(text), "missing_text", "缺少必要正文")
    return {
        "source_namespace": namespace,
        "source_record_id": source_id,
        "position": position,
        "speaker": speaker,
        "speaker_id": speaker_id,
        "occurred_at": occurred_at,
        "start": 0,
        "end": len(text),
    }


def legacy_batch(*, owner, subject, visibility, kind, namespace, source_id, row, entries, occurred_at, event_id=None):
    batch = assemble_batch(
        owner=owner,
        subject=subject,
        visibility=visibility,
        kind=kind,
        namespace=namespace,
        source_id=source_id,
        occurred_at=occurred_at,
        input_hash=digest([RULE_VERSION, owner, subject, row]),
        entries=entries,
        chunker=SONG_WINDOW,
        event_id=event_id,
    )
    freeze_created_at(batch, row.get("created_at") or occurred_at)
    return batch


def freeze_created_at(batch, created_at):
    for row in [batch.obj, batch.acceptance, *batch.nodes]:
        if row is not None:
            row["created_at"] = created_at or EPOCH
