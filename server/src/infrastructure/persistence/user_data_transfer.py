"""本人数据的逻辑快照与 SQL 事务恢复；不复制账号凭据或供应商索引。"""

from __future__ import annotations

import json
from collections import defaultdict
from datetime import datetime, timezone
from uuid import NAMESPACE_URL, uuid5

from sqlalchemy import func

from src.infrastructure.persistence import preferences as governed
from src.infrastructure.persistence.chat_history import begin_write, publish_conversation, reset_history
from src.infrastructure.persistence.conversation_order import conversation_order_columns
from src.infrastructure.persistence.database.sql_database import (
    CallMaintenanceBatch,
    CallSession,
    ChatHistoryMessage,
    ChatRound,
    CognitiveMaintenanceBatch,
    Conversation,
    ConversationContext,
    DynamicComment,
    DynamicPost,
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


def _external(row):
    return as_json(row["meta_data"]).get("_transfer_external") is True


class UserDataRepository:
    def __init__(self, session_factory):
        self._sessions = session_factory

    def snapshot(self, user_id, scope="all"):
        if scope not in _SCOPES:
            raise ValueError("INVALID_TRANSFER_SCOPE")
        with self._sessions() as db:
            db.connection().exec_driver_sql("BEGIN")
            user = db.get(User, user_id)
            if user is None:
                raise ValueError("USER_NOT_FOUND")
            payload = {
                "format": "agentluo-data",
                "version": 2,
                "scope": scope,
                "source_format": "native",
                "source_user_id": user_id,
                "exported_at": datetime.now(timezone.utc).isoformat(),
                "conversations": [],
                "contexts": [],
                "memories": [],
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
                payload["profile"] = {
                    "description": user.description or "",
                    "preferences": governed.load(db, user_id).ordinary(),
                }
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

    def receipt(self, user_id, preview_id):
        """只读本人 SQL 权威提交回执；旁路结果文件失效时仍可确认已经提交。"""
        with self._sessions() as db:
            row = db.get(MemoryEventBatch, _RECEIPT_PREFIX + preview_id)
            if row is None or row.subject_user_id != user_id:
                return None
            return self._receipt_value(row, preview_id)

    def require_no_pending(self, user_id, preview_id=None):
        with self._sessions() as db:
            self.require_no_pending_in_transaction(db, user_id, preview_id)

    @staticmethod
    def require_no_pending_in_transaction(db, user_id, preview_id=None):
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
        publish=None,
        receipt=None,
        legacy_images=None,
        preference_update=None,
    ):
        """Apply business rows in one SQL transaction with media publication and a receipt."""
        if type(payload.get("version")) is not int or payload["version"] != 2:
            raise ValueError("UNSUPPORTED_TRANSFER_VERSION")
        scope = payload["scope"]
        if scope not in _SCOPES or mode not in {"merge", "replace"}:
            raise ValueError("INVALID_TRANSFER_MODE_OR_SCOPE")
        with self._sessions() as db, db.begin():
            begin_write(db)
            self.require_no_pending_in_transaction(db, user_id)
            user = db.get(User, user_id)
            if user is None:
                raise ValueError("USER_NOT_FOUND")
            states = self._context_states(db, user) if scope in {"chat", "all"} else {}
            if mode == "replace":
                self._delete_scope(db, user_id, scope)
                db.flush()
            preserved = set(states) if mode == "merge" else set()
            next_indices = self._next_conversation_indices(db, user_id)
            imported, skipped, native = self._apply_rows(
                db,
                user_id,
                payload,
                preserved,
                next_indices,
                legacy_images or {},
            )
            if scope in {"memory", "all"}:
                self._apply_profile(user, payload["profile"], mode)
                if preference_update:
                    self._apply_preferences(db, user_id, *preference_update)
            if scope in {"chat", "all"}:
                self._apply_contexts(db, user, payload, mode, states, native)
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

    def _apply_rows(self, db, user_id, payload, preserved, next_indices, legacy_images):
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
    def _apply_profile(user, profile, mode):
        if mode == "replace" or not user.description:
            user.description = profile.get("description", "")

    @staticmethod
    def _apply_preferences(db, uid, version, updates):
        state, _ = governed.isolate_legacy(db, uid)
        if state.revision != version:
            raise ValueError("PREFERENCE_CONFLICT")
        for key, value in updates.items():
            state.set_value(key, value)
        if updates:
            state.advance()
            governed.save(db, uid, state)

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
    def _delete_scope(db, user_id, scope):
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
            db.query(MemoryEventBatch).filter(
                MemoryEventBatch.subject_user_id == user_id,
                ~MemoryEventBatch.identity.startswith(_RECEIPT_PREFIX),
            ).delete(synchronize_session=False)
        UserDataRepository._delete_business(db, user_id, scope)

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
