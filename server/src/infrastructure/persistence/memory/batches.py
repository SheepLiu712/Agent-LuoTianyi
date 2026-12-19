"""同一规则生成记忆正本批次及歌曲索引恢复批次。"""

import hashlib
import json
from datetime import datetime, timezone
from uuid import NAMESPACE_URL, uuid5

from .chunking import split_content
from .records import AcceptanceRow, AcceptedSong, ContentRow, MaterialMapItem, MemoryWriteBatch, ObjectRow, SongRecord


def batch_identity(owner: str | None, namespace: str, source_id: str) -> tuple[str, str]:
    identity = json.dumps([owner, namespace, source_id], ensure_ascii=False)
    return tuple(str(uuid5(NAMESPACE_URL, prefix + identity)) for prefix in ("memory-object:", "memory-source:"))


def assemble_batch(
    *,
    owner: str,
    subject: str | None,
    visibility: str,
    kind: str,
    namespace: str,
    source_id: str,
    occurred_at: str | None,
    input_hash: str,
    entries: list[tuple[str, str, list[MaterialMapItem]]],
    chunker: str,
    event_id: str | None = None,
    dynamic_reply: tuple[str, str, str] | None = None,
) -> MemoryWriteBatch:
    object_id, acceptance_id = batch_identity(None if kind == "song" else owner, namespace, source_id)
    if event_id is not None:
        object_id, _ = batch_identity(owner, "citywalk_event", event_id)
    object_namespace = "citywalk_event" if event_id is not None else namespace
    object_source = event_id if event_id is not None else source_id
    if dynamic_reply is not None:
        object_id, _ = batch_identity(owner, "dynamic_post", dynamic_reply[0])
    now = datetime.now(timezone.utc).isoformat()
    obj: ObjectRow | None = (
        None
        if dynamic_reply is not None
        else {
            "id": object_id,
            "kind": {"accepted_fact": "fact", "dynamic_post": "dynamic_thread"}.get(kind, kind),
            "owner_character_id": owner,
            "subject_user_id": subject,
            "visibility": visibility,
            "source_namespace": object_namespace,
            "source_record_id": object_source,
            "occurred_at": occurred_at,
            "created_at": now,
        }
    )
    acceptance: AcceptanceRow = {
        "id": acceptance_id,
        "owner_character_id": owner,
        "source_namespace": namespace,
        "source_record_id": source_id,
        "input_kind": kind,
        "object_id": object_id,
        "input_hash": input_hash,
        "created_at": now,
    }
    nodes: list[ContentRow] = []
    for position, (content_kind, text, mapping) in enumerate(entries):
        content_id = str(uuid5(NAMESPACE_URL, acceptance_id + ":" + content_kind))
        content_time = occurred_at
        if event_id is not None:
            material = mapping[0]
            identity = json.dumps([owner, "citywalk_material", material["source_record_id"]], ensure_ascii=False)
            content_id = str(uuid5(NAMESPACE_URL, "memory-content:" + identity))
            content_time = material["occurred_at"]
            material["report_id"] = source_id
        nodes.append(
            {
                "id": content_id,
                "object_id": object_id,
                "acceptance_id": acceptance_id,
                "content_kind": content_kind,
                "position": position,
                "owner_character_id": owner,
                "subject_user_id": subject,
                "visibility": visibility,
                "content": text,
                "material_map": mapping,
                "reply_to_content_id": None,
                "occurred_at": content_time,
                "created_at": now,
                "index_state": "pending",
                "index_config_hash": None,
            }
        )
    fragments = [fragment for node in nodes for fragment in split_content(node, chunker)]
    return MemoryWriteBatch(obj, acceptance, nodes, fragments, dynamic_reply)


def song_hash(song: SongRecord) -> str:
    return hashlib.sha256(json.dumps(song, ensure_ascii=False, sort_keys=True).encode()).hexdigest()


def song_batch(accepted: AcceptedSong, chunker: str) -> MemoryWriteBatch:
    song = accepted.record
    if song_hash(song) != accepted.input_hash:
        raise ValueError("persisted song does not match its acceptance hash; retry with the original song material")
    batch = assemble_batch(
        owner=accepted.owner,
        subject=None,
        visibility="public",
        kind="song",
        namespace="song",
        source_id=song["uuid"],
        occurred_at=accepted.occurred_at,
        input_hash=accepted.input_hash,
        entries=song_contents(song, accepted.occurred_at),
        chunker=chunker,
    )
    if batch.acceptance["object_id"] != accepted.object_id:
        raise ValueError("persisted song has an invalid memory object identity")
    return batch


def song_contents(song: SongRecord, occurred_at: str | None) -> list[tuple[str, str, list[MaterialMapItem]]]:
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
                    "occurred_at": occurred_at,
                    "start": 0,
                    "end": len(text),
                }
            ],
        )
        for kind, text in parts
    ]
