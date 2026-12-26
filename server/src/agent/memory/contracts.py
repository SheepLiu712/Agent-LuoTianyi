"""记忆写入、检索和选择的公开契约。"""

from dataclasses import dataclass, field
from datetime import date, datetime
from typing import Literal, Protocol

from src.domain.dynamic_access import DynamicCommentAccess, DynamicPostAccess

MemoryVisibility = Literal["user_character_private", "user_private", "character_private", "public"]
MemoryInputKind = Literal[
    "chat_round", "proactive", "accepted_fact", "song", "citywalk", "dynamic_post", "dynamic_comment"
]


class MemoryConflictError(ValueError):
    """同一来源被用于不同内容。"""


class MemoryIndexNotReadyError(RuntimeError):
    """索引配置不匹配或索引尚未完成。"""


@dataclass(frozen=True)
class MemoryAccess:
    character_id: str
    user_id: str | None


class DynamicPermissionReader(Protocol):
    """读取可访问根帖的当前可见性及允许访问的指定评论标识。"""

    def read_memory_permissions(
        self, user_id: str | None, character_id: str, post_id: str, comment_ids: set[str]
    ) -> tuple[DynamicPostAccess, dict[str, DynamicCommentAccess]]: ...


@dataclass(frozen=True)
class UserProfileSnapshot:
    user_id: str
    description: str


@dataclass(frozen=True)
class ProfileHistory:
    summary: str
    recent_conversation: tuple[str, ...]


@dataclass(frozen=True)
class ProfileProposal:
    user_id: str
    description: str


@dataclass(frozen=True)
class ProfileCommitResult:
    status: Literal["updated", "unchanged"]
    profile: UserProfileSnapshot


@dataclass(frozen=True)
class MemorySourceRef:
    namespace: Literal[
        "chat_message",
        "chat_round",
        "accepted_fact",
        "legacy_memory",
        "song",
        "citywalk_event",
        "citywalk_report",
        "citywalk_material",
        "dynamic_post",
        "dynamic_comment",
    ]
    record_id: str


@dataclass(frozen=True)
class DynamicReplyInput:
    thread_post_ref: MemorySourceRef
    reply_to_ref: MemorySourceRef


@dataclass(frozen=True)
class TextMemoryMaterial:
    source_ref: MemorySourceRef
    speaker: Literal["user", "character"] | None
    speaker_id: str | None
    text: str
    occurred_at: datetime | None
    citywalk_role: Literal["summary", "observation"] | None


@dataclass(frozen=True)
class SongMemoryMaterial:
    song_id: str
    name: str
    aliases: tuple[str, ...]
    introduction: str
    lyrics: str | None
    uploader: str | None
    singers: tuple[str, ...]
    lyric_keywords: tuple[str, ...]


@dataclass(frozen=True)
class MemoryInput:
    kind: MemoryInputKind
    source_ref: MemorySourceRef | None
    owner_character_id: str
    subject_user_id: str | None
    visibility: MemoryVisibility
    occurred_at: datetime | None
    materials: tuple[TextMemoryMaterial | SongMemoryMaterial, ...]
    event_id: str | None
    dynamic_link: DynamicReplyInput | None


@dataclass(frozen=True)
class MemoryNodeRef:
    node_type: Literal["object", "content"]
    node_id: str


@dataclass(frozen=True)
class MemoryWriteResult:
    object_ref: MemoryNodeRef
    memory_ids: tuple[str, ...]
    status: Literal["created", "unchanged"]


MemoryObjectKind = Literal["chat_round", "proactive", "fact", "song", "citywalk", "dynamic_thread", "text_record"]
MemoryContentKind = Literal[
    "user_turn",
    "character_turn",
    "statement",
    "song_identity",
    "introduction",
    "lyrics",
    "summary",
    "observation",
    "post",
    "comment",
    "original_text",
]


@dataclass(frozen=True)
class MemoryQuery:
    """查询范围只缩小访问集合。"""

    text: str
    now: datetime
    timezone: str
    scopes: tuple[Literal["public", "character", "user"], ...]
    kinds: tuple[MemoryObjectKind, ...] = ()
    object_ref: MemoryNodeRef | None = None
    date_from: date | None = None
    date_to: date | None = None
    song_id: str | None = None
    event_id: str | None = None


@dataclass(frozen=True)
class MemoryObjectView:
    ref: MemoryNodeRef
    kind: MemoryObjectKind
    title: str | None
    occurred_at: datetime | None


@dataclass(frozen=True)
class MemoryContentView:
    content_ref: MemoryNodeRef
    text: str
    speaker: Literal["user", "character"] | None
    speaker_id: str | None
    occurred_at: datetime | None


@dataclass(frozen=True)
class MemoryCandidate:
    object: MemoryObjectView
    content_kind: MemoryContentKind
    materials: tuple[MemoryContentView, ...]
    truncated: bool = False


@dataclass(frozen=True)
class RecallCounts:
    vector: int = 0
    keyword: int = 0
    fused: int = 0
    direct: int = 0


@dataclass(frozen=True)
class MemoryCandidates:
    items: tuple[MemoryCandidate, ...]
    truncated: bool = False
    truncation_reasons: tuple[Literal["node_limit", "token_limit"], ...] = ()
    counts: RecallCounts = field(default_factory=RecallCounts, compare=False, repr=False)


@dataclass(frozen=True)
class MemorySelectionContext:
    reply_text: str
    recent_materials: tuple[TextMemoryMaterial, ...]
    present_source_refs: tuple[MemorySourceRef, ...]
    user_profile: str
    previous_content_refs: tuple[MemoryNodeRef, ...] = ()
    complete_chat_rounds: bool = False


@dataclass(frozen=True)
class MemoryBudget:
    max_items: int
    max_tokens: int


@dataclass(frozen=True)
class ExcludedMemory:
    content_ref: MemoryNodeRef
    reason: Literal["duplicate", "already_in_context", "irrelevant", "budget", "access_revoked", "unavailable"]


@dataclass(frozen=True)
class SelectedMemory:
    object: MemoryObjectView
    materials: tuple[MemoryContentView, ...]
    source_truncated: bool


@dataclass(frozen=True)
class SelectedMemories:
    items: tuple[SelectedMemory, ...]
    excluded: tuple[ExcludedMemory, ...]
    token_count: int
    source_truncated: bool
