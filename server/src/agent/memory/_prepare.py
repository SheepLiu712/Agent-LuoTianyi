"""将一次输入转换为四表记录；不查询原始业务数据库。"""

import hashlib
import json
from datetime import datetime, timezone
from uuid import NAMESPACE_URL, uuid5

from src.infrastructure.persistence.memory.records import (
    AcceptanceRow,
    ContentRow,
    FragmentInput,
    MaterialMapItem,
    MemoryWriteBatch,
    ObjectRow,
)

from ._input import canonical_json, contents
from .contracts import MemoryInput


def prepare(value: MemoryInput) -> MemoryWriteBatch:
    """组织业务内容及整内容切片，不依赖模型、索引配置或数据库。"""
    ref = value.source_ref or value.materials[0].source_ref
    identity = json.dumps([value.owner_character_id, ref.namespace, ref.record_id], ensure_ascii=False)
    object_id = str(uuid5(NAMESPACE_URL, "memory-object:" + identity))
    acceptance_id = str(uuid5(NAMESPACE_URL, "memory-source:" + identity))
    payload = canonical_json(value)
    normalized = json.loads(payload)
    now = datetime.now(timezone.utc).isoformat()
    obj: ObjectRow = {
        "id": object_id,
        "kind": "fact" if value.kind == "accepted_fact" else value.kind,
        "owner_character_id": value.owner_character_id,
        "subject_user_id": value.subject_user_id,
        "visibility": value.visibility,
        "source_namespace": ref.namespace,
        "source_record_id": ref.record_id,
        "occurred_at": normalized["occurred_at"],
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
    for position, (kind, indexes) in enumerate(contents(value)):
        text, mapping = combine(normalized["materials"], indexes)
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
                "occurred_at": normalized["occurred_at"],
                "created_at": now,
                "index_state": "pending",
                "index_config_hash": None,
            }
        )
    fragments: list[FragmentInput] = [
        {
            "content_id": n["id"],
            "position": 0,
            "start_offset": 0,
            "end_offset": len(n["content"]),
            "chunk_text": n["content"],
        }
        for n in nodes
    ]
    return MemoryWriteBatch(obj, acceptance, nodes, fragments)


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
