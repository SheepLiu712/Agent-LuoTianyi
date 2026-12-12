"""将业务输入转换为正式材料，交给统一存储。"""

import hashlib
import json
from dataclasses import asdict

from src.infrastructure.persistence.memory.batches import assemble_batch
from src.infrastructure.persistence.memory.chunking import WHOLE_CONTENT
from src.infrastructure.persistence.memory.records import MaterialMapItem, MemoryWriteBatch, SongRecord

from ._input import canonical_json, contents
from .contracts import MemoryInput, SongMemoryMaterial


def prepare(value: MemoryInput, chunker: str = WHOLE_CONTENT) -> MemoryWriteBatch:
    """组织正式文字材料和检索切片。"""
    ref = value.source_ref or value.materials[0].source_ref
    payload = canonical_json(value)
    normalized = json.loads(payload)
    return assemble_batch(
        owner=value.owner_character_id,
        subject=value.subject_user_id,
        visibility=value.visibility,
        kind=value.kind,
        namespace=ref.namespace,
        source_id=ref.record_id,
        occurred_at=normalized["occurred_at"],
        input_hash=hashlib.sha256(payload.encode()).hexdigest(),
        entries=[(kind, *combine(normalized["materials"], indexes)) for kind, indexes in contents(value)],
        chunker=chunker,
        event_id=value.event_id,
        dynamic_reply=(
            (
                value.dynamic_link.thread_post_ref.record_id,
                value.dynamic_link.reply_to_ref.namespace,
                value.dynamic_link.reply_to_ref.record_id,
            )
            if value.dynamic_link is not None
            else None
        ),
    )


def song_record(material: SongMemoryMaterial) -> SongRecord:
    data = asdict(material)
    data["uuid"] = data.pop("song_id")
    for field in ("lyrics", "uploader"):
        if data[field] is not None and not data[field].strip():
            data[field] = None
    return data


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
