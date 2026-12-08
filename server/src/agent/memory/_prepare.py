"""将一次输入转换为四表记录；不查询原始业务数据库。"""

import hashlib
import json
from dataclasses import asdict
from datetime import datetime, timezone
from uuid import NAMESPACE_URL, uuid5

from src.infrastructure.persistence.memory.chunking import WHOLE_CONTENT, split_content
from src.infrastructure.persistence.memory.records import (
    AcceptanceRow,
    ContentRow,
    MaterialMapItem,
    MemoryWriteBatch,
    ObjectRow,
    SongRecord,
)

from ._input import canonical_json, contents
from .contracts import MemoryInput, MemorySourceRef, SongMemoryMaterial


def prepare(value: MemoryInput, chunker: str = WHOLE_CONTENT) -> MemoryWriteBatch:
    """组织业务内容及整内容切片，不依赖模型、索引配置或数据库。"""
    song = song_record(value.materials[0]) if value.kind == "song" else None
    ref = MemorySourceRef("song", song["uuid"]) if song else value.source_ref or value.materials[0].source_ref
    owner = None if song else value.owner_character_id
    identity = json.dumps([owner, ref.namespace, ref.record_id], ensure_ascii=False)
    object_id = str(uuid5(NAMESPACE_URL, "memory-object:" + identity))
    acceptance_id = str(uuid5(NAMESPACE_URL, "memory-source:" + identity))
    payload = json.dumps(song, ensure_ascii=False, sort_keys=True) if song else canonical_json(value)
    normalized = json.loads(payload)
    occurred_at = None if song else normalized["occurred_at"]
    now = datetime.now(timezone.utc).isoformat()
    obj: ObjectRow = {
        "id": object_id,
        "kind": "fact" if value.kind == "accepted_fact" else value.kind,
        "owner_character_id": value.owner_character_id,
        "subject_user_id": value.subject_user_id,
        "visibility": value.visibility,
        "source_namespace": ref.namespace,
        "source_record_id": ref.record_id,
        "occurred_at": occurred_at,
        "created_at": now,
    }
    acceptance: AcceptanceRow = {
        "id": acceptance_id,
        "owner_character_id": value.owner_character_id,
        "source_namespace": ref.namespace,
        "source_record_id": ref.record_id,
        "input_kind": value.kind,
        "object_id": object_id,
        "input_hash": hashlib.sha256(payload.encode()).hexdigest(),
        "created_at": now,
    }
    nodes: list[ContentRow] = []
    if song:
        entries = song_contents(song)
    else:
        entries = [(kind, *combine(normalized["materials"], indexes)) for kind, indexes in contents(value)]
    for position, (kind, text, mapping) in enumerate(entries):
        nodes.append(
            {
                "id": str(uuid5(NAMESPACE_URL, acceptance_id + ":" + kind)),
                "object_id": object_id,
                "acceptance_id": acceptance_id,
                "content_kind": kind,
                "position": position,
                "owner_character_id": value.owner_character_id,
                "subject_user_id": value.subject_user_id,
                "visibility": value.visibility,
                "content": text,
                "material_map": mapping,
                "reply_to_content_id": None,
                "occurred_at": occurred_at,
                "created_at": now,
                "index_state": "pending",
                "index_config_hash": None,
            }
        )
    fragments = [fragment for node in nodes for fragment in split_content(node, chunker)]
    return MemoryWriteBatch(obj, acceptance, nodes, fragments, song)


def song_record(material: SongMemoryMaterial) -> SongRecord:
    data = asdict(material)
    data["uuid"] = data.pop("song_id")
    for field in ("lyrics", "uploader"):
        if data[field] is not None and not data[field].strip():
            data[field] = None
    return data


def song_contents(song: SongRecord) -> list[tuple[str, str, list[MaterialMapItem]]]:
    identity = "\n".join((song["name"], *song["aliases"]))
    intro = [song["introduction"]]
    if song["uploader"]:
        intro.append(f"上传者：{song['uploader']}")
    if song["singers"]:
        intro.append("演唱者：" + "、".join(song["singers"]))
    parts = [("song_identity", identity), ("introduction", "\n".join(intro))]
    if song["lyrics"]:
        parts.append(("lyrics", song["lyrics"]))
    return [
        (
            kind,
            text,
            [
                {
                    "source_namespace": "song",
                    "source_record_id": song["uuid"],
                    "position": 0,
                    "speaker": None,
                    "speaker_id": None,
                    "occurred_at": None,
                    "start": 0,
                    "end": len(text),
                }
            ],
        )
        for kind, text in parts
    ]


def combine(materials: list[dict], indexes: list[int]) -> tuple[str, list[MaterialMapItem]]:
    """拼接指定侧的正文，保留各原始消息的位置、来源和作者。"""
    texts, mapping, offset = [], [], 0
    for index in indexes:
        item = materials[index]
        text = item["text"]
        mapping.append(
            {
                "source_namespace": item["source_ref"]["namespace"],
                "source_record_id": item["source_ref"]["record_id"],
                "position": index,
                "speaker": item["speaker"],
                "speaker_id": item["speaker_id"],
                "occurred_at": item["occurred_at"],
                "start": offset,
                "end": offset + len(text),
            }
        )
        texts.append(text)
        offset += len(text) + 1
    return "\n".join(texts), mapping
