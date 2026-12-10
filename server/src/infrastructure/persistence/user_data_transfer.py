"""本人数据的逻辑快照与 SQL 事务恢复；不复制账号凭据或供应商索引。"""

from __future__ import annotations

import json
from collections import defaultdict
from datetime import datetime, timezone
from uuid import NAMESPACE_URL, uuid5

from sqlalchemy import func, or_

from src.infrastructure.persistence.chat_history import begin_write, publish_conversation, reset_history
from src.infrastructure.persistence.conversation_order import conversation_order_columns
from src.infrastructure.persistence.database.sql_database import (
    AgentMemoryRecord,
    CallMaintenanceBatch,
    CallSession,
    ChatHistoryMessage,
    ChatRound,
    CognitiveMaintenanceBatch,
    Conversation,
    ConversationContext,
    DynamicComment,
    DynamicPost,
    MemoryChunkRecord,
    MemoryEdgeRecord,
    MemoryEventBatch,
    User,
)
from src.infrastructure.persistence.transfer_business import apply_business, business_snapshot

_SCOPES = {"chat", "memory", "all"}
_LOCAL_METADATA = {
    "_transfer_origin",
    "_transfer_order",
    "_transfer_media_origin",
    "_transfer_call_origin",
    "_transfer_history_only",
    "image_server_path",
    "image_client_path",
}
_MEMORY_TIMES = {"created_at", "happened_at", "last_accessed_at"}
_RECEIPT_PREFIX = "data-transfer-commit:"


class TransferConflict(ValueError):
    """归档身份与现存内容不一致，不能把去重变成静默覆盖。"""


class PendingRestore(RuntimeError):
    """该账号已有已提交的恢复，旧预览编号可继续使用。"""

    def __init__(self, preview_id, result):
        self.details = {key: result[key] for key in ("scope", "success", "committed", "failed_phase", "backup_id")}
        self.details["preview_id"] = preview_id
        super().__init__("USER_DATA_TRANSFER_RESTORE_PENDING")


def as_json(value):
    if isinstance(value, str):
        return json.loads(value) if value else {}
    return value or {}


def dump_json(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"))


def parse_time(value):
    if value is None:
        return None
    result = value if isinstance(value, datetime) else datetime.fromisoformat(str(value).replace("Z", "+00:00"))
    # 既有 SQL 时间线使用本地 naive 时间；保留本地显示与排序语义。
    return result.astimezone().replace(tzinfo=None) if result.tzinfo else result


def stable_id(kind, user_id, source_user_id, identity):
    if source_user_id == user_id:
        return identity
    return str(uuid5(NAMESPACE_URL, dump_json(["agentluo-transfer", kind, user_id, source_user_id, identity])))


def _metadata(value):
    return {key: item for key, item in as_json(value).items() if key not in _LOCAL_METADATA}


def _row_dict(row, *, exclude=()):
    result = {}
    for column in row.__table__.columns:
        if column.name in exclude:
            continue
        value = getattr(row, column.name)
        if isinstance(value, datetime):
            value = value.isoformat()
        if column.name == "meta_data":
            value = as_json(value)
        result[column.name] = value
    return result


def _chunks(row):
    return row.get("chunks") or [{"chunk_text": row["content"], "chunk_type": "content"}]


def _chunk_values(chunks):
    return sorted((chunk["chunk_text"], chunk.get("chunk_type", "content")) for chunk in chunks)


def _external(row):
    return as_json(row["meta_data"]).get("_transfer_external") is True


class UserDataRepository:
    def __init__(self, session_factory):
        self._sessions = session_factory

    def snapshot(self, user_id, scope="all", *, version=1):
        if scope not in _SCOPES:
            raise ValueError("INVALID_TRANSFER_SCOPE")
        with self._sessions() as db:
            db.connection().exec_driver_sql("BEGIN")
            user = db.get(User, user_id)
            if user is None:
                raise ValueError("USER_NOT_FOUND")
            payload = {
                "format": "agentluo-data",
                "version": version,
                "scope": scope,
                "source_format": "native",
                "source_user_id": user_id,
                "exported_at": datetime.now(timezone.utc).isoformat(),
                "conversations": [],
                "contexts": [],
                "memories": [],
                "memory_edges": [],
                "profile": {},
                "media": [],
                "warnings": [],
            }
            if scope in {"chat", "all"}:
                payload["conversations"] = [
                    _row_dict(row)
                    for row in db.query(Conversation).filter_by(user_id=user_id).order_by(*conversation_order_columns())
                ]
                known = {row["uuid"] for row in payload["conversations"]}
                for row in db.query(ChatHistoryMessage).filter_by(user_id=user_id).order_by(ChatHistoryMessage.index):
                    if row.uuid not in known:
                        exported = _row_dict(row, exclude={"epoch", "client_request_id"})
                        exported["meta_data"]["_transfer_history_only"] = True
                        payload["conversations"].append(exported)
                payload["conversations"].sort(
                    key=lambda row: (
                        row["index"] is not None,
                        row["index"] or 0,
                        row["timestamp"],
                        row["uuid"],
                    )
                )
                payload["contexts"] = list(self._context_states(db, user).values())
            if scope in {"memory", "all"}:
                if version == 1:
                    self._snapshot_memory(db, user_id, payload)
                payload["profile"] = {"description": user.description or "", "preferences": as_json(user.preferences)}
            if version == 2:
                payload.pop("memory_edges")
                payload.update(business_snapshot(db, user_id, scope, _row_dict))
                payload.update(memory_objects=[], memory_acceptances=[])
            return payload

    def link_legacy_image(self, user_id, conversation_id, media_id, mime_type):
        """只为本人现存图片接纳已校验的受控媒体身份，不接收文件路径。"""
        with self._sessions() as db, db.begin():
            row = db.get(Conversation, conversation_id)
            if row is None or row.user_id != user_id or row.type != "image":
                raise TransferConflict("LEGACY_IMAGE_OWNER_MISMATCH")
            metadata = as_json(row.meta_data)
            previous = metadata.get("media_id")
            if previous and previous != media_id:
                raise TransferConflict("LEGACY_IMAGE_REFERENCE_CHANGED")
            metadata.update(media_id=media_id, mime_type=mime_type)
            row.meta_data = dump_json(metadata)

    @staticmethod
    def _snapshot_memory(db, user_id, payload):
        records = db.query(AgentMemoryRecord).filter_by(subject_user_id=user_id).order_by(AgentMemoryRecord.id).all()
        for record in records:
            row = _row_dict(record)
            row["chunks"] = [
                {"chunk_text": chunk.chunk_text, "chunk_type": chunk.chunk_type}
                for chunk in sorted(record.chunks, key=lambda item: item.id)
            ]
            payload["memories"].append(row)
        ids = [row.id for row in records]
        if ids:
            payload["memory_edges"] = [
                _row_dict(edge)
                for edge in db.query(MemoryEdgeRecord)
                .filter(MemoryEdgeRecord.from_memory_id.in_(ids), MemoryEdgeRecord.to_memory_id.in_(ids))
                .order_by(MemoryEdgeRecord.id)
            ]

    def backfill_legacy(self, user_id, vectors):
        """仅提升本人且尚未关联正本的旧向量；稳定身份使导出重试幂等。"""
        count = 0
        with self._sessions() as db, db.begin():
            if db.get(User, user_id) is None:
                raise ValueError("USER_NOT_FOUND")
            for vector in vectors:
                _, _, character_id = self._legacy_fields(user_id, vector)
                linked = db.query(MemoryChunkRecord).filter_by(embedding_id=vector["id"]).first()
                if linked is not None:
                    record = db.get(AgentMemoryRecord, linked.memory_record_id)
                    if record is None or (record.subject_user_id, record.owner_character_id, linked.chunk_text) != (
                        user_id,
                        character_id,
                        vector["content"],
                    ):
                        raise TransferConflict("LEGACY_MEMORY_LINK_CONFLICT")
                    continue
                if "memory_scope" in vector["metadata"]:
                    raise TransferConflict("CANONICAL_VECTOR_WITHOUT_MEMORY")
                row = self._legacy_row(user_id, vector)
                if self._add_memory(db, user_id, row, {(row["id"], 0): vector["id"]}):
                    count += 1
        return count

    @staticmethod
    def _legacy_fields(user_id, vector):
        metadata, content, identity = vector["metadata"], vector["content"], vector["id"]
        if not isinstance(metadata, dict) or metadata.get("user_id") != user_id:
            raise ValueError("LEGACY_MEMORY_OWNER_MISMATCH")
        character_id = metadata.get("owner_character_id", "luotianyi")
        if not all(isinstance(item, str) and item.strip() for item in (identity, content, character_id)):
            raise ValueError("LEGACY_MEMORY_INVALID")
        return identity, content, character_id

    @classmethod
    def _legacy_row(cls, user_id, vector):
        identity, content, character_id = cls._legacy_fields(user_id, vector)
        metadata = vector["metadata"]
        return {
            "id": stable_id("legacy-memory", user_id, "legacy-vector", identity),
            "owner_character_id": character_id,
            "subject_user_id": user_id,
            "memory_type": "user_fact" if metadata.get("memory_type") == "user_memory" else "interaction_event",
            "visibility": "private",
            "source": "legacy_vector",
            "content": content,
            "summary": None,
            "importance": 0.5,
            "confidence": 1.0,
            "emotional_valence": None,
            "happened_at": None,
            "created_at": parse_time(metadata.get("timestamp") or "1970-01-01T00:00:00"),
            "last_accessed_at": None,
            "meta_data": {"legacy_vector_id": identity, "legacy_metadata": metadata},
        }

    def receipt(self, user_id, preview_id):
        """只读本人 SQL 权威提交回执；旁路结果文件失效时仍可确认已经提交。"""
        with self._sessions() as db:
            row = db.get(MemoryEventBatch, _RECEIPT_PREFIX + preview_id)
            if row is None or row.subject_user_id != user_id:
                return None
            return self._receipt_value(row, preview_id)

    def update_receipt_warnings(self, user_id, preview_id, warnings):
        """补写提交后的清理告警，保持事务确定的导入结果及备份编号。"""
        with self._sessions() as db, db.begin():
            row = db.get(MemoryEventBatch, _RECEIPT_PREFIX + preview_id)
            if row is None or row.subject_user_id != user_id:
                raise TransferConflict("TRANSFER_RECEIPT_NOT_FOUND")
            previous = self._receipt_value(row, preview_id)
            previous["warnings"] = warnings
            row.candidates = dump_json(previous)

    def require_no_pending(self, user_id, preview_id=None):
        with self._sessions() as db:
            self._require_no_pending(db, user_id, preview_id)

    @staticmethod
    def _require_no_pending(db, user_id, preview_id=None):
        pending = (
            db.query(MemoryEventBatch)
            .filter(
                MemoryEventBatch.subject_user_id == user_id,
                MemoryEventBatch.identity.startswith(_RECEIPT_PREFIX),
                func.json_extract(MemoryEventBatch.candidates, "$.success") == 0,
                MemoryEventBatch.identity != _RECEIPT_PREFIX + (preview_id or ""),
            )
            .first()
        )
        if pending is not None:
            identity = pending.identity.removeprefix(_RECEIPT_PREFIX)
            raise PendingRestore(identity, UserDataRepository._receipt_value(pending, identity))

    def finish_receipt(self, user_id, preview_id, imported_memories, total_memories):
        with self._sessions() as db, db.begin():
            begin_write(db)
            row = db.get(MemoryEventBatch, _RECEIPT_PREFIX + preview_id)
            if row is None or row.subject_user_id != user_id:
                raise TransferConflict("TRANSFER_RECEIPT_MISSING")
            result = self._receipt_value(row, preview_id)
            result.update(success=True, failed_phase=None)
            result["imported"]["memories"] = imported_memories
            result["skipped"]["memories"] = total_memories - imported_memories
            result.pop("_recovery", None)
            row.candidates = dump_json(result)
        return result

    @staticmethod
    def _receipt_value(row, preview_id):
        try:
            envelope, result = as_json(row.envelope), as_json(row.candidates)
            if envelope != {"kind": "data_transfer_commit", "preview_id": preview_id}:
                raise ValueError("invalid receipt identity")
            if not isinstance(result, dict) or result.get("committed") is not True:
                raise ValueError("invalid receipt result")
        except (TypeError, ValueError):
            raise TransferConflict("TRANSFER_RECEIPT_INVALID") from None
        return result

    @staticmethod
    def _write_receipt(db, user_id, receipt, payload, imported, skipped):
        identity = _RECEIPT_PREFIX + receipt["preview_id"]
        if db.get(MemoryEventBatch, identity) is not None:
            raise TransferConflict("TRANSFER_RECEIPT_ALREADY_EXISTS")
        result = {
            "success": "recovery" not in receipt,
            "committed": True,
            "failed_phase": "index" if "recovery" in receipt else None,
            "imported": imported,
            "skipped": skipped,
            "backup_id": receipt.get("backup_id"),
            "warnings": payload.get("warnings", []),
        }
        if "recovery" in receipt:
            result["_recovery"] = receipt["recovery"]
            result["scope"] = payload["scope"]
        db.add(
            MemoryEventBatch(
                identity=identity,
                subject_user_id=user_id,
                envelope=dump_json({"kind": "data_transfer_commit", "preview_id": receipt["preview_id"]}),
                candidates=dump_json(result),
            )
        )
        db.flush()

    def apply(
        self,
        user_id,
        payload,
        *,
        mode,
        vector_ids=None,
        publish=None,
        receipt=None,
        legacy_images=None,
    ):
        """单事务接纳已重绑定的归档；投影发布失败或 SQL commit 失败均向上传播。

        已有关联的相同分块会消费 vector_ids；缺失关联则在本事务补齐后发布投影。
        调用者须在本方法失败时 rollback 投影，成功后 finish。
        """
        scope = payload["scope"]
        if scope not in _SCOPES or mode not in {"merge", "replace"}:
            raise ValueError("INVALID_TRANSFER_MODE_OR_SCOPE")
        vector_ids = {} if vector_ids is None else vector_ids
        with self._sessions() as db, db.begin():
            begin_write(db)
            if payload["version"] == 2:
                self._require_no_pending(db, user_id)
            user = db.get(User, user_id)
            if user is None:
                raise ValueError("USER_NOT_FOUND")
            states = self._context_states(db, user) if scope in {"chat", "all"} else {}
            if mode == "replace":
                self._delete_scope(db, user_id, scope, version=payload["version"])
                db.flush()
            preserved = set(states) if mode == "merge" else set()
            next_indices = self._next_conversation_indices(db, user_id)
            imported, skipped, native = self._apply_rows(
                db,
                user_id,
                payload,
                vector_ids,
                preserved,
                next_indices,
                legacy_images or {},
            )
            if scope in {"memory", "all"}:
                self._apply_edges(db, user_id, payload.get("memory_edges", []))
                self._apply_profile(user, payload["profile"], mode)
            if scope in {"chat", "all"}:
                self._apply_contexts(db, user, payload, mode, states, native)
            if payload["version"] == 2:
                apply_business(db, payload, parse_time, _row_dict)
            db.flush()
            if publish is not None:
                publish()
            if receipt is not None:
                self._write_receipt(db, user_id, receipt, payload, imported, skipped)
            return imported, skipped

    @staticmethod
    def _next_conversation_indices(db, user_id):
        rows = (
            db.query(Conversation.character_id, func.max(Conversation.index))
            .filter(Conversation.user_id == user_id)
            .group_by(Conversation.character_id)
            .all()
        )
        return {character: int(value or 0) for character, value in rows}

    def _apply_rows(self, db, user_id, payload, vector_ids, preserved, next_indices, legacy_images):
        imported = {"conversations": 0, "memories": 0}
        skipped = {"conversations": 0, "memories": 0}
        native = defaultdict(list)
        if payload["scope"] in {"chat", "all"}:
            for row in payload["conversations"]:
                character = row["character_id"]
                candidate = next_indices.get(character, 0) + 1
                history_only = character in preserved
                added = self._add_conversation(
                    db,
                    user_id,
                    row,
                    history_only=history_only,
                    index=candidate,
                    legacy_image=legacy_images.get(row["uuid"]),
                )
                (imported if added else skipped)["conversations"] += 1
                if added:
                    next_indices[character] = candidate
                    if not _external(row) and not history_only:
                        native[character].append(row)
        if payload["version"] == 1 and payload["scope"] in {"memory", "all"}:
            for row in payload["memories"]:
                added = self._add_memory(db, user_id, row, vector_ids)
                (imported if added else skipped)["memories"] += 1
        return imported, skipped, native

    @staticmethod
    def _add_conversation(db, user_id, row, *, history_only=False, index, legacy_image=None):
        if row.get("user_id") != user_id:
            raise TransferConflict("CONVERSATION_OWNER_MISMATCH")
        existing = db.get(Conversation, row["uuid"])
        values = {key: row[key] for key in ("uuid", "character_id", "source", "type", "content")}
        values.update(
            user_id=user_id,
            timestamp=parse_time(row["timestamp"]),
            index=index,
            meta_data=dump_json(row["meta_data"]),
        )
        if existing is not None:
            if any(
                getattr(existing, key) != value for key, value in values.items() if key not in {"meta_data", "index"}
            ):
                raise TransferConflict("CONVERSATION_IDENTITY_CONFLICT")
            current_metadata = _metadata(existing.meta_data)
            if legacy_image and not current_metadata.get("media_id"):
                current_metadata.update(legacy_image)
            if current_metadata != _metadata(row["meta_data"]):
                raise TransferConflict("CONVERSATION_METADATA_CONFLICT")
            # 目标账号序号由本账号当前时间线决定，重放不比较源包序号。
            return False
        # 缓存路径不接受包内提供的服务器路径，也不成为未来历史查询的直接文件入口。
        values["meta_data"] = dump_json(
            {
                key: value
                for key, value in as_json(row["meta_data"]).items()
                if key not in {"image_server_path", "image_client_path"}
            }
        )
        if history_only:
            metadata = as_json(values["meta_data"])
            metadata["_transfer_history_only"] = True
            values["meta_data"] = dump_json(metadata)
        conversation = Conversation(**values)
        publish_conversation(db, conversation, allow_import=True)
        db.add(conversation)
        db.flush()
        return True

    @staticmethod
    def _memory_values(user_id, row):
        if row.get("subject_user_id") != user_id:
            raise TransferConflict("MEMORY_OWNER_MISMATCH")
        values = {column.name: row[column.name] for column in AgentMemoryRecord.__table__.columns if column.name in row}
        values["subject_user_id"] = user_id
        values["meta_data"] = dump_json(row.get("meta_data", {}))
        for key in _MEMORY_TIMES:
            values[key] = parse_time(values.get(key))
        return values

    def _add_memory(self, db, user_id, row, vector_ids):
        values = self._memory_values(user_id, row)
        existing = db.get(AgentMemoryRecord, row["id"])
        if existing is not None:
            for key, value in values.items():
                if key == "last_accessed_at":
                    continue
                actual = getattr(existing, key)
                matches = _metadata(actual) == _metadata(value) if key == "meta_data" else actual == value
                if not matches:
                    raise TransferConflict("MEMORY_IDENTITY_CONFLICT")
            existing.last_accessed_at = max(
                (time for time in (existing.last_accessed_at, values.get("last_accessed_at")) if time is not None),
                default=None,
            )
            persisted = [{"chunk_text": c.chunk_text, "chunk_type": c.chunk_type} for c in existing.chunks]
            # SQL-only 正本没有 chunks 时，可移植的默认分块只代表原 content。
            persisted = persisted or [{"chunk_text": existing.content, "chunk_type": "content"}]
            if _chunk_values(persisted) != _chunk_values(_chunks(row)):
                raise TransferConflict("MEMORY_CHUNK_CONFLICT")
            self._link_missing_memory_embeddings(db, existing, _chunks(row), vector_ids)
            return False
        db.add(AgentMemoryRecord(**values))
        db.flush()
        for index, chunk in enumerate(_chunks(row)):
            db.add(
                MemoryChunkRecord(
                    id=str(uuid5(NAMESPACE_URL, dump_json(["transfer-chunk", row["id"], index]))),
                    memory_record_id=row["id"],
                    chunk_text=chunk["chunk_text"],
                    chunk_type=chunk.get("chunk_type", "content"),
                    embedding_id=vector_ids.get((row["id"], index)),
                )
            )
        db.flush()
        return True

    @staticmethod
    def _link_missing_memory_embeddings(db, record, chunks, vector_ids):
        # 包内分块顺序可能不同；同文分块优先消费已有链接，避免重复发布。
        available = defaultdict(list)
        for chunk in sorted(record.chunks, key=lambda item: (item.embedding_id is not None, item.id)):
            available[(chunk.chunk_text, chunk.chunk_type)].append(chunk)
        linked = {chunk.embedding_id for chunk in record.chunks if chunk.embedding_id is not None}
        # 先消费本次身份已存在的同文投影，避免重复分块的待补身份被旧链接占用。
        ordered = sorted(enumerate(chunks), key=lambda item: vector_ids.get((record.id, item[0])) not in linked)
        for index, values in ordered:
            key = (record.id, index)
            matches = available[(values["chunk_text"], values.get("chunk_type", "content"))]
            chunk = matches.pop() if matches else None
            if chunk is not None and chunk.embedding_id is not None:
                vector_ids.pop(key, None)
            elif vector_ids.get(key) is not None:
                if chunk is None:
                    chunk = MemoryChunkRecord(
                        id=str(uuid5(NAMESPACE_URL, dump_json(["transfer-chunk", record.id, index]))),
                        memory_record_id=record.id,
                        chunk_text=values["chunk_text"],
                        chunk_type=values.get("chunk_type", "content"),
                    )
                    db.add(chunk)
                chunk.embedding_id = vector_ids[key]

    @staticmethod
    def _apply_edges(db, user_id, edges):
        for row in edges:
            endpoints = [db.get(AgentMemoryRecord, row[key]) for key in ("from_memory_id", "to_memory_id")]
            if any(record is None or record.subject_user_id != user_id for record in endpoints):
                raise TransferConflict("MEMORY_EDGE_OWNER_MISMATCH")
            values = {
                "id": row["id"],
                "from_memory_id": row["from_memory_id"],
                "to_memory_id": row["to_memory_id"],
                "relation_type": row["relation_type"],
                "weight": row.get("weight", 1.0),
                "created_at": parse_time(row.get("created_at")),
                "meta_data": dump_json(row.get("meta_data", {})),
            }
            existing = db.get(MemoryEdgeRecord, row["id"])
            if existing is None:
                db.add(MemoryEdgeRecord(**values))
            elif any(
                (
                    _metadata(existing.meta_data) != _metadata(value)
                    if key == "meta_data"
                    else getattr(existing, key) != value
                )
                for key, value in values.items()
            ):
                raise TransferConflict("MEMORY_EDGE_IDENTITY_CONFLICT")
            db.flush()

    @staticmethod
    def _apply_profile(user, profile, mode):
        if mode == "replace" or not user.description:
            user.description = profile.get("description", "")
        if mode == "replace" or not as_json(user.preferences):
            user.preferences = dump_json(profile.get("preferences", {}))

    @staticmethod
    def _eligible_rows(db, user_id):
        return [
            _row_dict(row)
            for row in db.query(Conversation).filter_by(user_id=user_id).order_by(*conversation_order_columns())
            if not any(
                as_json(row.meta_data).get(key, False) for key in ("_transfer_external", "_transfer_history_only")
            )
        ]

    def _context_states(self, db, user):
        states = {
            row.character_id: _row_dict(row, exclude={"id", "user_id"})
            for row in db.query(ConversationContext).filter_by(user_id=user.uuid)
        }
        if "luotianyi" not in states and (user.context_summary or user.context_memory_count):
            states["luotianyi"] = {
                "character_id": "luotianyi",
                "context_summary": user.context_summary or "",
                "context_memory_count": user.context_memory_count or 0,
                "maintenance_entry_id": None,
                "updated_at": (user.created_at or datetime(1970, 1, 1)).isoformat(),
            }
        return states

    def _apply_contexts(self, db, user, payload, mode, states, native):
        incoming = {row["character_id"]: row for row in payload.get("contexts", [])}
        eligible = self._eligible_rows(db, user.uuid)
        characters = set(incoming) | {row["character_id"] for row in payload["conversations"]}
        for character in characters:
            if mode == "merge" and character in states:
                continue
            rows = [row for row in eligible if row["character_id"] == character]
            original = incoming.get(character, {})
            state = self._restored_context(rows, original, native[character])
            context = db.query(ConversationContext).filter_by(user_id=user.uuid, character_id=character).first()
            if context is None:
                context = ConversationContext(user_id=user.uuid, character_id=character)
                db.add(context)
            for key, value in state.items():
                setattr(context, key, value)
            if character == "luotianyi":
                user.context_summary = context.context_summary
                user.context_memory_count = context.context_memory_count
        user.all_memory_count = len(eligible)
        if mode == "replace" and "luotianyi" not in characters:
            user.context_summary, user.context_memory_count = "", 0

    @staticmethod
    def _restored_context(rows, original, added):
        by_id = {row["uuid"]: index for index, row in enumerate(rows)}
        progress = original.get("maintenance_entry_id")
        if progress is not None and progress not in by_id:
            raise TransferConflict("CONTEXT_PROGRESS_OUTSIDE_SCOPE")
        count = min(original.get("context_memory_count", len(added)), len(rows))
        state = {
            "context_summary": original.get("context_summary", ""),
            "context_memory_count": count,
            "maintenance_entry_id": progress,
        }
        if original.get("updated_at"):
            state["updated_at"] = parse_time(original["updated_at"])
        return state

    @staticmethod
    def _delete_scope(db, user_id, scope, *, version):
        if scope in {"all", "chat"}:
            reset_history(db, user_id)
            for model in (
                CognitiveMaintenanceBatch,
                CallMaintenanceBatch,
                CallSession,
                ConversationContext,
                Conversation,
            ):
                db.query(model).filter_by(user_id=user_id).delete(synchronize_session=False)
        if scope in {"all", "memory"}:
            if version == 1:
                UserDataRepository._delete_legacy_memory(db, user_id)
            db.query(MemoryEventBatch).filter(
                MemoryEventBatch.subject_user_id == user_id,
                ~MemoryEventBatch.identity.startswith(_RECEIPT_PREFIX),
            ).delete(synchronize_session=False)
        if version == 2:
            UserDataRepository._delete_business(db, user_id, scope)

    @staticmethod
    def _delete_legacy_memory(db, user_id):
        ids = [value for (value,) in db.query(AgentMemoryRecord.id).filter_by(subject_user_id=user_id)]
        if ids:
            db.query(MemoryEdgeRecord).filter(
                or_(MemoryEdgeRecord.from_memory_id.in_(ids), MemoryEdgeRecord.to_memory_id.in_(ids))
            ).delete(synchronize_session=False)
            db.query(MemoryChunkRecord).filter(MemoryChunkRecord.memory_record_id.in_(ids)).delete(
                synchronize_session=False
            )
            db.query(AgentMemoryRecord).filter(AgentMemoryRecord.id.in_(ids)).delete(synchronize_session=False)

    @staticmethod
    def _delete_business(db, user_id, scope):
        if scope in {"chat", "all"}:
            db.query(ChatRound).filter_by(user_id=user_id).delete(synchronize_session=False)
        if scope in {"memory", "all"}:
            roots = db.query(DynamicPost.id).filter_by(owner_user_id=user_id, visibility="private")
            db.query(DynamicComment).filter(
                DynamicComment.owner_user_id == user_id, DynamicComment.dynamic_id.in_(roots.statement)
            ).delete(synchronize_session=False)
            # ?????????????
            db.query(DynamicPost).filter(
                DynamicPost.owner_user_id == user_id,
                DynamicPost.visibility == "private",
                ~DynamicPost.id.in_(db.query(DynamicComment.dynamic_id).statement),
            ).delete(synchronize_session=False)
