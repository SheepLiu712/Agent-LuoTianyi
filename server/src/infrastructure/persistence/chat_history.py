"""用户可见消息、稳定序号和持久发送回执的同事务存储。"""

from __future__ import annotations

import json
from dataclasses import dataclass
from datetime import datetime
from hashlib import sha256
from uuid import uuid4
from weakref import WeakKeyDictionary

from sqlalchemy import event, text
from sqlalchemy.orm import Session

_listeners = WeakKeyDictionary()


@event.listens_for(Session, "after_commit")
def _committed(session):
    notices = session.info.pop("chat_history_notices", [])
    for callback in tuple(_listeners.get(session.get_bind(), ())):
        for notice in notices:
            callback(notice)


@event.listens_for(Session, "after_rollback")
def _rolled_back(session):
    session.info.pop("chat_history_notices", None)


def _notice(db, state, row=None):
    notice = {
        "user_id": state.user_id,
        "character_id": state.character_id,
        "history_epoch": state.epoch,
        "latest_index": state.latest_index,
        "event_type": "history.changed" if row is None else "message.committed",
    }
    if row is not None:
        metadata = json.loads(row.meta_data)
        media = []
        purpose = {"image": "image", "audio": "user_audio"}.get(row.type)
        if purpose:
            media.append({"purpose": purpose, "available": True})
            if purpose == "user_audio":
                media[0]["duration_ms"] = metadata["duration_ms"]
        notice["item"] = {
            "uuid": row.uuid,
            "index": row.index,
            "type": row.type,
            "source": row.source,
            "content": row.content,
            "timestamp": row.timestamp.isoformat(sep=" "),
            "client_request_id": row.client_request_id,
            "media": media,
        }
    db.info.setdefault("chat_history_notices", []).append(notice)


class HistoryEpochMismatch(RuntimeError):
    """请求属于已失效历史，调用方必须重新同步。"""


class SubmissionConflict(RuntimeError):
    """同一发送请求标识不能提交不同内容。"""


class InvalidHistoryQuery(ValueError):
    """明确的调用参数错误，不用于包装内部存储或媒体损坏。"""


@dataclass(frozen=True)
class AdmissionReceipt:
    message_uuid: str
    index: int
    history_epoch: str
    client_request_id: str
    duplicate: bool = False

    def payload(self) -> dict:
        return {
            "message_uuid": self.message_uuid,
            "index": self.index,
            "history_epoch": self.history_epoch,
            "client_request_id": self.client_request_id,
        }


def begin_write(db) -> None:
    """在读取序号前取得 SQLite 写锁；不同进程不能同时分配或越序提交。"""
    db.execute(text("BEGIN IMMEDIATE"))


def _metadata(value) -> dict:
    value = json.loads(value) if isinstance(value, str) else value or {}
    return {
        key: item
        for key, item in value.items()
        if key not in {"image_client_path", "image_server_path", "_history_epoch"}
    }


def _visible_content(kind: str, content: str) -> str:
    if kind == "image":
        return ""
    return "[语音消息]" if kind == "audio" else content


def ensure_state(db, user_id: str, character_id: str):
    from src.infrastructure.persistence.database.sql_database import ChatHistoryState, Conversation, User

    state = db.get(ChatHistoryState, (user_id, character_id))
    if state is not None:
        return state
    if db.get(User, user_id) is None:
        raise LookupError("历史所属用户不存在")
    state = ChatHistoryState(user_id=user_id, character_id=character_id, epoch=str(uuid4()), latest_index=0)
    db.add(state)
    db.flush()
    rows = db.query(Conversation).filter_by(user_id=user_id, character_id=character_id).all()
    # 旧 schema 的 NULL 序号沿用启动迁移规则：按旧可见顺序追加，不移动已有序号。
    maximum = max((row.index for row in rows if row.index is not None), default=0)
    for row in sorted((row for row in rows if row.index is None), key=lambda row: (row.timestamp, row.uuid)):
        maximum += 1
        row.index = maximum
    rows.sort(key=lambda row: row.index)
    for row in rows:
        if type(row.index) is not int or row.index <= state.latest_index:
            raise RuntimeError("历史序号缺失或冲突，不能自动迁移")
        state.latest_index = row.index
        db.add(_from_conversation(row, state.epoch))
    db.flush()
    return state


def _from_conversation(row, epoch):
    from src.infrastructure.persistence.database.sql_database import ChatHistoryMessage

    return ChatHistoryMessage(
        uuid=row.uuid,
        user_id=row.user_id,
        character_id=row.character_id,
        epoch=epoch,
        index=row.index,
        timestamp=row.timestamp,
        source=row.source,
        type=row.type,
        content=_visible_content(row.type, row.content),
        meta_data=json.dumps(_metadata(row.meta_data), ensure_ascii=False),
    )


def check_epoch(state, expected_epoch):
    if expected_epoch is not None and state.epoch != expected_epoch:
        raise HistoryEpochMismatch("HISTORY_EPOCH_MISMATCH")


def publish_conversation(db, row, *, expected_epoch=None, allow_import=False) -> int:
    """认知记录共享已接纳序号；角色输出和导入记录在此取得新序号。"""
    from src.infrastructure.persistence.database.sql_database import ChatHistoryMessage, ChatSubmission

    state = ensure_state(db, row.user_id, row.character_id)
    check_epoch(state, expected_epoch)
    receipt = db.query(ChatSubmission).filter_by(message_uuid=row.uuid).first()
    if receipt is not None and expected_epoch is None and not allow_import:
        check_epoch(state, receipt.epoch)
    existing = db.get(ChatHistoryMessage, row.uuid)
    if existing is not None:
        if (existing.user_id, existing.character_id, existing.type) != (row.user_id, row.character_id, row.type):
            raise SubmissionConflict("MESSAGE_IDENTITY_CONFLICT")
        return existing.index
    state.latest_index += 1
    row.index = state.latest_index
    visible = _from_conversation(row, state.epoch)
    db.add(visible)
    db.flush()
    _notice(db, state, None if allow_import or row.type == "call" else visible)
    return row.index


def reset_history(db, user_id: str) -> None:
    """调用者与清空/替换在同一写事务执行，回执保留为旧版本身份凭据。"""
    from src.infrastructure.persistence.database.sql_database import ChatHistoryMessage, ChatHistoryState, Conversation

    characters = {value for (value,) in db.query(Conversation.character_id).filter_by(user_id=user_id).distinct()}
    characters.update(value for (value,) in db.query(ChatHistoryState.character_id).filter_by(user_id=user_id))
    for character_id in characters:
        state = ensure_state(db, user_id, character_id)
        state.epoch = str(uuid4())
        state.latest_index = 0
        _notice(db, state)
    db.query(ChatHistoryMessage).filter_by(user_id=user_id).delete(synchronize_session=False)
    db.flush()


def migrate_chat_history(sessions) -> None:
    from src.infrastructure.persistence.database.sql_database import Conversation

    with sessions() as db:
        begin_write(db)
        for user_id, character_id in db.query(Conversation.user_id, Conversation.character_id).distinct().all():
            ensure_state(db, user_id, character_id)
        db.commit()


class ChatHistoryStore:
    """所有接纳写入持有数据库写锁，提交前不会对外发布更大序号。"""

    def __init__(self, sessions):
        self._sessions = sessions

    def subscribe(self, callback):
        with self._sessions() as db:
            engine = db.get_bind()
        listeners = _listeners.setdefault(engine, [])
        listeners.append(callback)

        def unsubscribe():
            listeners.remove(callback)

        return unsubscribe

    def state(self, user_id: str, character_id: str = "luotianyi") -> dict:
        with self._sessions() as db:
            begin_write(db)
            state = ensure_state(db, user_id, character_id)
            result = {"history_epoch": state.epoch, "latest_index": state.latest_index}
            db.commit()
            return result

    def accept(self, user_id, character_id, request_id, item, *, expected_epoch=None) -> AdmissionReceipt:
        from src.infrastructure.persistence.database.sql_database import ChatSubmission

        if not isinstance(request_id, str) or not request_id.strip() or len(request_id) > 128:
            raise ValueError("发送请求标识无效")
        if item.source != "user" or item.type not in {"text", "image", "audio"}:
            raise ValueError("接纳入口只接受用户文本、图片或语音")
        metadata = _metadata(item.data)
        if item.type in {"image", "audio"} and not metadata.get("media_id"):
            raise ValueError("媒体消息必须引用已持久保存的媒体")
        body = [item.type, item.content if item.type == "text" else "", metadata]
        fingerprint = sha256(json.dumps(body, sort_keys=True, ensure_ascii=False).encode()).hexdigest()
        with self._sessions() as db:
            begin_write(db)
            state = ensure_state(db, user_id, character_id)
            check_epoch(state, expected_epoch)
            key = (user_id, character_id, state.epoch, request_id)
            previous = db.get(ChatSubmission, key)
            if expected_epoch is None and previous is None:
                old = (
                    db.query(ChatSubmission)
                    .filter_by(user_id=user_id, character_id=character_id, request_id=request_id)
                    .first()
                )
                if old is not None:
                    raise HistoryEpochMismatch("HISTORY_EPOCH_MISMATCH")
            if previous is not None:
                if previous.fingerprint != fingerprint:
                    raise SubmissionConflict("SUBMISSION_CONTENT_CONFLICT")
                result = AdmissionReceipt(previous.message_uuid, previous.index, state.epoch, request_id, True)
            else:
                result = self._accept_new(db, state, request_id, item, metadata, fingerprint)
            db.commit()
            return result

    @staticmethod
    def _accept_new(db, state, request_id, item, metadata, fingerprint):
        from src.infrastructure.persistence.database.sql_database import ChatHistoryMessage, ChatSubmission

        message_uuid = item.uuid or str(uuid4())
        if db.get(ChatHistoryMessage, message_uuid) is not None:
            raise SubmissionConflict("MESSAGE_IDENTITY_CONFLICT")
        state.latest_index += 1
        visible = ChatHistoryMessage(
            uuid=message_uuid,
            user_id=state.user_id,
            character_id=state.character_id,
            epoch=state.epoch,
            index=state.latest_index,
            timestamp=datetime.fromisoformat(item.timestamp),
            source="user",
            type=item.type,
            content=_visible_content(item.type, item.content),
            meta_data=json.dumps(metadata, ensure_ascii=False),
            client_request_id=request_id,
        )
        db.add(visible)
        db.add(
            ChatSubmission(
                user_id=state.user_id,
                character_id=state.character_id,
                epoch=state.epoch,
                request_id=request_id,
                message_uuid=message_uuid,
                index=state.latest_index,
                fingerprint=fingerprint,
            )
        )
        db.flush()
        _notice(db, state, visible)
        return AdmissionReceipt(message_uuid, state.latest_index, state.epoch, request_id)

    def page(self, user_id, character_id, epoch, *, after_index=0, through_index, direction="desc", limit=50):
        from src.infrastructure.persistence.database.sql_database import ChatHistoryMessage

        if type(limit) is not int or not 1 <= limit <= 200 or direction not in {"asc", "desc"}:
            raise InvalidHistoryQuery("分页数量或方向无效")
        if any(type(value) is not int for value in (after_index, through_index)):
            raise InvalidHistoryQuery("分页序号必须为整数")
        with self._sessions() as db:
            begin_write(db)
            state = ensure_state(db, user_id, character_id)
            check_epoch(state, epoch)
            if not 0 <= after_index <= through_index <= state.latest_index:
                raise InvalidHistoryQuery("分页范围越界")
            query = db.query(ChatHistoryMessage).filter_by(user_id=user_id, character_id=character_id)
            query = query.filter(ChatHistoryMessage.index > after_index, ChatHistoryMessage.index <= through_index)
            order = ChatHistoryMessage.index.asc() if direction == "asc" else ChatHistoryMessage.index.desc()
            rows = query.order_by(order).limit(limit + 1).all()
            has_more = len(rows) > limit
            rows = rows[:limit]
            lo, hi = after_index, through_index
            boundary = None
            if has_more:
                boundary = rows[-1].index if direction == "asc" else rows[-1].index - 1
                if direction == "asc":
                    hi = boundary
                else:
                    lo = boundary
            result = {
                "history_epoch": state.epoch,
                "snapshot_latest_index": state.latest_index,
                "items": [self.message_dict(row) for row in sorted(rows, key=lambda row: row.index)],
                "covered_range": {"after_index": lo, "through_index": hi},
                "has_more": has_more,
                "next_boundary": boundary,
            }
            db.commit()
            return result

    @staticmethod
    def message_dict(row):
        return {
            "uuid": row.uuid,
            "index": row.index,
            "timestamp": row.timestamp.isoformat(sep=" "),
            "source": row.source,
            "type": row.type,
            "content": row.content,
            "client_request_id": row.client_request_id,
            "data": json.loads(row.meta_data),
        }

    def receipt(self, user_id, character_id, message_uuid, *, expected_epoch=None):
        from src.infrastructure.persistence.database.sql_database import ChatSubmission

        with self._sessions() as db:
            begin_write(db)
            state = ensure_state(db, user_id, character_id)
            check_epoch(state, expected_epoch)
            row = (
                db.query(ChatSubmission)
                .filter_by(user_id=user_id, character_id=character_id, message_uuid=message_uuid)
                .first()
            )
            if row is None:
                return None
            check_epoch(state, row.epoch)
            result = AdmissionReceipt(row.message_uuid, row.index, row.epoch, row.request_id, True)
            db.commit()
            return result

    def media_rows(self, user_id, character_id, epoch, identities):
        from src.infrastructure.persistence.database.sql_database import ChatHistoryMessage

        with self._sessions() as db:
            begin_write(db)
            state = ensure_state(db, user_id, character_id)
            check_epoch(state, epoch)
            rows = (
                db.query(ChatHistoryMessage)
                .filter(
                    ChatHistoryMessage.user_id == user_id,
                    ChatHistoryMessage.character_id == character_id,
                    ChatHistoryMessage.uuid.in_(identities),
                )
                .all()
            )
            result = {row.uuid: self.message_dict(row) for row in rows}
            db.commit()
            return result
