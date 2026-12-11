"""将数据库服务的历史格式转换为上下文数据类型。"""

import json
import re
from dataclasses import asdict
from datetime import datetime
from typing import TYPE_CHECKING
from uuid import UUID

from src.domain.call import CallContent, CallEndReason, CallOutcome
from src.domain.conversation_type import ConversationItem

from .models import (
    AudioContent,
    AudioUnderstandingStatus,
    ContextIdentity,
    ConversationEntry,
    ConversationSnapshot,
    ConversationSummary,
    ImageContent,
    SongContent,
    TextContent,
    UserContextSnapshot,
    UserPreferences,
    UserProfile,
)

if TYPE_CHECKING:
    from src.agent.memory.contracts import UserProfileSnapshot
    from src.infrastructure.persistence.database.services.conversation_service import ConversationService


class _Storage:
    def __init__(self, database: "ConversationService", identity: ContextIdentity) -> None:
        self.database = database
        self.identity = identity
        self._history_epoch = None

    def require_user(self) -> str:
        if self.identity.user_id is None:
            raise ValueError("无用户的交互不能写入用户资料或正式对话")
        return self.identity.user_id

    def load_user(self, profile: "UserProfileSnapshot | None" = None) -> UserContextSnapshot:
        if self.identity.user_id is None:
            return UserContextSnapshot()
        user_id = self.identity.user_id
        # ConversationService 从 SQLite 读取画像，离线创建上下文也使用同一正本。
        description = profile.description if profile is not None else self.database.get_user_description(user_id)
        if description is None:
            raise LookupError("上下文所属用户不存在")
        return UserContextSnapshot(UserProfile(description), self.load_preferences())

    def load_preferences(self) -> UserPreferences:
        """读取数据库中的最新偏好，不修改其它用户资料。"""
        data = dict(self.database.get_user_preferences(self.require_user()) or {})
        return UserPreferences(
            relationship=data.get("relationship", ""),
            speaking_style=data.get("speaking_style", ""),
            personality_traits=tuple(data.get("personality_traits") or ()),
            custom_context=data.get("custom_context", ""),
            personality_text=data.get("#sym:personality_text", ""),
        )

    def save_profile(self, profile: UserProfile) -> None:
        if not self.database.update_user_description(self.require_user(), profile.description):
            raise RuntimeError("用户画像保存失败")

    def save_preferences(self, preferences: UserPreferences) -> None:
        user_id = self.require_user()
        data = dict(self.database.get_user_preferences(user_id) or {})
        data.update(asdict(preferences))
        data["personality_traits"] = list(preferences.personality_traits)
        data["#sym:personality_text"] = data.pop("personality_text")
        if not self.database.save_user_preferences(user_id, data):
            raise RuntimeError("用户偏好保存失败")

    def load_conversation(self) -> tuple[ConversationSnapshot, int]:
        if self.identity.user_id is None:
            return ConversationSnapshot(), 0
        data = self.database.get_conversation_context_state(
            self.identity.user_id,
            character_id=self.identity.character_id,
        )
        if self._history_epoch is None:
            self._history_epoch = data.get("history_epoch")
        entries = tuple(
            sorted(
                (_decode_entry(item, self.identity.user_id) for item in data["conversations"]),
                key=lambda entry: entry.sort_key,
            )
        )
        return ConversationSnapshot(ConversationSummary(data["summary"]), entries), data["context_count"]

    def load_call_conversation_seed(self, *, requested_at: datetime) -> ConversationSnapshot:
        """读取通话只读种子；窗口判定和最多 30 条限制由持久化服务负责。"""
        data = self.database.get_call_conversation_seed_state(
            self.require_user(),
            character_id=self.identity.character_id,
            requested_at=requested_at,
        )
        summary = data.get("summary")
        conversations = data.get("conversations")
        if not isinstance(summary, str) or not isinstance(conversations, list):
            return ConversationSnapshot()
        try:
            entries = tuple(
                sorted(
                    (_decode_entry(item, self.identity.user_id) for item in conversations),
                    key=lambda entry: entry.sort_key,
                )
            )
        except (KeyError, TypeError, ValueError, json.JSONDecodeError):
            return ConversationSnapshot()
        return ConversationSnapshot(ConversationSummary(summary), entries)

    def append(self, entries: tuple[ConversationEntry, ...], *, round_id: str | None = None) -> None:
        items = [_encode_entry(entry) for entry in entries]
        for item in items:
            if self._history_epoch is not None:
                item.data = dict(item.data or {})
                item.data.setdefault("_history_epoch", self._history_epoch)
        ids = self.database.add_conversations(
            self.require_user(),
            items,
            character_id=self.identity.character_id,
            **({"round_id": round_id} if round_id is not None else {}),
        )
        if ids != [entry.entry_id for entry in entries]:
            raise RuntimeError("对话记录保存失败")

    def compact(self, summary: ConversationSummary, keep_recent: int, count: int) -> None:
        if not self.database.compact_conversation_context(
            self.require_user(),
            summary.text,
            keep_recent,
            expected_context_count=count,
            character_id=self.identity.character_id,
        ):
            raise RuntimeError("对话总结保存失败或上下文已经改变")


def _decode_entry(item: dict, user_id: str = "") -> ConversationEntry:
    data = item.get("meta_data") or {}
    if isinstance(data, str):
        data = json.loads(data)
    kind, text = item["type"], item["content"]
    if kind == "text":
        content = TextContent(text, tuple(data.get("terms") or ()))
    elif kind == "image":
        content = ImageContent(
            text,
            data.get("image_client_path"),
            data.get("image_server_path"),
            data.get("mime_type"),
            tuple(data.get("terms") or ()),
            data.get("media_id"),
        )
    elif kind == "audio":
        content = AudioContent(
            media_id=data["media_id"],
            mime_type=data["mime_type"],
            duration_ms=data["duration_ms"],
            understanding_status=AudioUnderstandingStatus(data["understanding_status"]),
            transcript=data.get("transcript"),
            emotion=data.get("emotion"),
            sound_description=data.get("sound_description"),
        )
        if content.text != text:
            raise ValueError("音频历史内容与结构化元数据不一致")
    elif kind == "sing":
        song = data.get("song")
        if not song:
            legacy = re.match(r"^(?:（唱歌）：《([^》]+)》|（唱了《([^》]+)》）)", text)
            if legacy is None:
                raise ValueError("演唱历史缺少曲名且不符合旧版格式")
            song = next(value for value in legacy.groups() if value)
        content = SongContent(text, song, data.get("segment"))
    elif kind == "call":
        content = _decode_call_content(data, text)
    else:
        raise ValueError(f"不支持的历史对话类型：{kind}")
    return ConversationEntry(
        item["uuid"],
        datetime.fromisoformat(item["timestamp"]),
        item["source"],
        content,
        item.get("index"),
    )


def _decode_call_content(data: dict, text: str) -> CallContent:
    content = CallContent(
        call_id=UUID(data["call_id"]),
        outcome=CallOutcome(data["outcome"]),
        active_duration_ms=data["active_duration_ms"],
        summary=data.get("summary"),
        end_reason=CallEndReason(data["end_reason"]),
    )
    if content.text != text:
        raise ValueError("通话历史内容与结构化元数据不一致")
    return content


def _encode_entry(entry: ConversationEntry) -> ConversationItem:
    content = entry.content
    kinds = {
        TextContent: "text",
        ImageContent: "image",
        AudioContent: "audio",
        SongContent: "sing",
        CallContent: "call",
    }
    data = asdict(content)
    text = data.pop("text")
    if entry.history_epoch is not None:
        data["_history_epoch"] = entry.history_epoch
    if isinstance(content, AudioContent):
        data["understanding_status"] = content.understanding_status.value
    elif isinstance(content, CallContent):
        data.update(call_id=str(content.call_id), outcome=content.outcome.value, end_reason=content.end_reason.value)
    return ConversationItem(
        entry.entry_id,
        entry.timestamp.isoformat(sep=" ", timespec="microseconds"),
        entry.source,
        kinds[type(content)],
        text,
        data or None,
    )
