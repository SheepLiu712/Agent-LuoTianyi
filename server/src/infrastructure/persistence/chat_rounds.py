"""聊天轮次的正式材料及记忆待写入登记。"""

import json
from collections.abc import Callable
from dataclasses import asdict, dataclass
from datetime import datetime, timezone
from typing import Literal

from sqlalchemy import func, select
from sqlalchemy.orm import Session

from src.infrastructure.persistence.chat_history import begin_write
from src.infrastructure.persistence.database.sql_database import ChatRound

RoundKind = Literal["chat_round", "proactive"]
FinalStatus = Literal["completed", "interrupted"]


@dataclass(frozen=True)
class FormalRoundMessage:
    message_id: str
    speaker: Literal["user", "character"]
    speaker_id: str
    text: str
    occurred_at: datetime


@dataclass(frozen=True)
class FrozenRoundWrite:
    round_id: str
    character_id: str
    user_id: str
    kind: RoundKind
    status: FinalStatus
    occurred_at: datetime
    materials: tuple[FormalRoundMessage, ...]


@dataclass(frozen=True)
class ChatRoundState:
    round_id: str
    character_id: str
    user_id: str
    kind: RoundKind
    status: Literal["open", "completed", "interrupted"]
    memory_write_state: Literal["none", "pending", "skipped", "written"]
    occurred_at: datetime
    materials: tuple[FormalRoundMessage, ...]


class ChatRoundStore:
    """保存业务方已确认的正式材料，并在结束轮次时冻结材料和登记待写入。"""

    def __init__(self, sessions: Callable[[], Session]) -> None:
        self._sessions = sessions

    def open_round(
        self,
        *,
        round_id: str,
        character_id: str,
        user_id: str,
        kind: RoundKind,
        user_messages: tuple[FormalRoundMessage, ...],
        occurred_at: datetime,
    ) -> None:
        if kind not in ("chat_round", "proactive") or bool(user_messages) != (kind == "chat_round"):
            raise ValueError(f"Invalid kind or user materials for round {round_id!r}: {kind!r}")
        if any(message.speaker != "user" for message in user_messages):
            raise ValueError(f"Expected user messages for round {round_id!r}")
        if len({message.message_id for message in user_messages}) != len(user_messages):
            raise ValueError(f"Duplicate user message ID in round {round_id!r}")

        with self._sessions() as db, db.begin():
            begin_write(db)
            row = db.get(ChatRound, round_id)
            if row is None:
                db.add(
                    ChatRound(
                        round_id=round_id,
                        character_id=character_id,
                        user_id=user_id,
                        kind=kind,
                        status="open",
                        memory_write_state="none",
                        occurred_at=occurred_at.isoformat(),
                        materials_json=_encode_messages(user_messages),
                    )
                )
            elif not _matches_open(row, character_id, user_id, kind, occurred_at, user_messages):
                raise ValueError(f"Round {round_id!r} is finalized or has a conflicting payload")

    def append_formal_reply(self, *, round_id: str, messages: tuple[FormalRoundMessage, ...]) -> None:
        with self._sessions() as db, db.begin():
            begin_write(db)
            self.append_formal_reply_in_transaction(db, round_id=round_id, messages=messages)

    def discard_unreplied(self, *, round_id: str) -> bool:
        """撤销被新输入取代的空回复尝试。正式角色消息已成立时保留轮次。"""
        with self._sessions() as db, db.begin():
            begin_write(db)
            row = _require_round(db, round_id)
            if (
                row.kind != "chat_round"
                or row.status != "open"
                or any(message.speaker == "character" for message in _decode_messages(row))
            ):
                return False
            db.delete(row)
            return True

    def settled_chat_rounds(
        self, *, character_id: str, user_id: str, message_ids: tuple[str, ...]
    ) -> tuple[tuple[FrozenRoundWrite, bool], ...]:
        """按正式用户消息查询已结束的轮次，并标明是否仍需重试写入。"""
        if not message_ids:
            return ()
        material = func.json_each(ChatRound.materials_json).table_valued("value")
        contains_message = (
            select(1)
            .select_from(material)
            .where(
                func.json_extract(material.c.value, "$.speaker") == "user",
                func.json_extract(material.c.value, "$.message_id").in_(message_ids),
            )
            .exists()
        )
        query = select(ChatRound).where(
            ChatRound.character_id == character_id,
            ChatRound.user_id == user_id,
            ChatRound.kind == "chat_round",
            ChatRound.memory_write_state.in_(("pending", "written")),
            contains_message,
        )
        with self._sessions() as db:
            rounds = [(_frozen_write(row), row.memory_write_state == "pending") for row in db.scalars(query)]
        return tuple(sorted(rounds, key=lambda item: _recovery_order(item[0])))

    @staticmethod
    def append_formal_reply_in_transaction(
        db: Session,
        *,
        round_id: str,
        messages: tuple[FormalRoundMessage, ...],
        owner: tuple[str, str] | None = None,
    ) -> None:
        """在保存对话正本的事务内登记正式角色消息。"""
        row = _require_round(db, round_id)
        if owner is not None and owner != (row.character_id, row.user_id):
            raise PermissionError(f"Round {round_id!r} has a different owner")
        if row.status != "open":
            raise ValueError(f"Round {round_id!r} is finalized")
        materials = _decode_messages(row)
        by_id = {message.message_id: message for message in materials}
        for message in messages:
            if message.speaker != "character":
                raise ValueError(f"Expected character messages for round {round_id!r}")
            previous = by_id.setdefault(message.message_id, message)
            if previous != message:
                raise ValueError(f"Conflicting message {message.message_id!r} in round {round_id!r}")
        if len(by_id) != len(materials):
            row.materials_json = _encode_messages(tuple(by_id.values()))

    def finalize_and_register_write(self, *, round_id: str, status: FinalStatus) -> FrozenRoundWrite | None:
        if status not in ("completed", "interrupted"):
            raise ValueError(f"Invalid final status for round {round_id!r}: {status!r}")
        with self._sessions() as db, db.begin():
            begin_write(db)
            row = _require_round(db, round_id)
            if row.status == "open":
                _finalize(row, status)
            if row.memory_write_state == "skipped":
                return None
            return _frozen_write(row)

    def mark_written(self, *, round_id: str) -> None:
        with self._sessions() as db, db.begin():
            begin_write(db)
            row = _require_round(db, round_id)
            if row.memory_write_state not in ("pending", "written"):
                raise ValueError(f"Round {round_id!r} has no registered memory write")
            row.memory_write_state = "written"

    def recover_pending_writes(self, *, character_id: str, user_id: str | None = None) -> tuple[FrozenRoundWrite, ...]:
        with self._sessions() as db, db.begin():
            begin_write(db)
            query = select(ChatRound).where(
                ChatRound.character_id == character_id,
                ChatRound.memory_write_state.in_(("none", "pending")),
            )
            if user_id is not None:
                query = query.where(ChatRound.user_id == user_id)
            pending = []
            for row in db.scalars(query):
                if row.status == "open":
                    _finalize(row, "interrupted")
                if row.memory_write_state == "pending":
                    pending.append(_frozen_write(row))
            return tuple(sorted(pending, key=_recovery_order))

    def get_round(self, round_id: str) -> ChatRoundState | None:
        """返回供检查使用的独立快照。"""
        with self._sessions() as db:
            row = db.get(ChatRound, round_id)
            if row is None:
                return None
            return ChatRoundState(
                row.round_id,
                row.character_id,
                row.user_id,
                row.kind,
                row.status,
                row.memory_write_state,
                datetime.fromisoformat(row.occurred_at),
                _decode_messages(row),
            )


def _encode_messages(messages: tuple[FormalRoundMessage, ...]) -> str:
    return json.dumps(
        [dict(asdict(message), occurred_at=message.occurred_at.isoformat()) for message in messages],
        ensure_ascii=False,
        sort_keys=True,
        separators=(",", ":"),
    )


def _decode_messages(row: ChatRound) -> tuple[FormalRoundMessage, ...]:
    return tuple(
        FormalRoundMessage(**dict(message, occurred_at=datetime.fromisoformat(message["occurred_at"])))
        for message in json.loads(row.materials_json)
    )


def _matches_open(
    row: ChatRound,
    character_id: str,
    user_id: str,
    kind: RoundKind,
    occurred_at: datetime,
    user_messages: tuple[FormalRoundMessage, ...],
) -> bool:
    return (
        row.status == "open"
        and (row.character_id, row.user_id, row.kind) == (character_id, user_id, kind)
        and datetime.fromisoformat(row.occurred_at) == occurred_at
        and tuple(message for message in _decode_messages(row) if message.speaker == "user") == user_messages
    )


def _require_round(db: Session, round_id: str) -> ChatRound:
    row = db.get(ChatRound, round_id)
    if row is None:
        raise KeyError(f"Chat round {round_id!r} does not exist")
    return row


def _finalize(row: ChatRound, status: FinalStatus) -> None:
    # 结束后禁止追加，原子提交的结束状态使已持久化的材料成为冻结输入。
    row.status = status
    row.memory_write_state = "skipped" if row.kind == "proactive" and not _decode_messages(row) else "pending"


def _frozen_write(row: ChatRound) -> FrozenRoundWrite:
    return FrozenRoundWrite(
        row.round_id,
        row.character_id,
        row.user_id,
        row.kind,
        row.status,
        datetime.fromisoformat(row.occurred_at),
        _decode_messages(row),
    )


def _recovery_order(write: FrozenRoundWrite) -> tuple[datetime, str]:
    occurred_at = write.occurred_at
    if occurred_at.tzinfo is None:
        occurred_at = occurred_at.replace(tzinfo=timezone.utc)
    return occurred_at, write.round_id
