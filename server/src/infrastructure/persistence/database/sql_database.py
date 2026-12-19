import os
import uuid
from datetime import datetime

from sqlalchemy import (
    Boolean,
    CheckConstraint,
    Column,
    DateTime,
    Engine,
    Float,
    ForeignKey,
    Index,
    Integer,
    String,
    Text,
    UniqueConstraint,
    create_engine,
    event,
    text,
)
from sqlalchemy.orm import declarative_base, relationship, sessionmaker

from src.utils.database_schema import guard_version, stamp

Base = declarative_base()


class MemoryEventBatch(Base):
    __tablename__ = "memory_event_batches"

    identity = Column(String, primary_key=True)
    subject_user_id = Column(String, nullable=True, index=True)
    envelope = Column(Text, nullable=False)
    candidates = Column(Text, nullable=False)


# ————————————
# 基本表：用户、注册码和对话记录
# ————————————
class InteractionPreference(Base):
    """每对用户和角色的当前版本。旧用户表只作为一次性迁移来源。"""

    __tablename__ = "interaction_preferences"
    user_id = Column(String, primary_key=True)
    character_id = Column(String, primary_key=True)
    revision = Column(String, nullable=False)
    state_json = Column(Text, nullable=False)
    has_pending = Column(Integer, nullable=False, index=True)


class PreferenceReceipt(Base):
    """短时恢复提交结果，不保存原始表单。"""

    __tablename__ = "preference_receipts"
    user_id = Column(String, primary_key=True)
    character_id = Column(String, primary_key=True)
    request_id = Column(String, primary_key=True)
    fingerprint = Column(String, nullable=False)
    expires = Column(Integer, nullable=False, index=True)
    result_json = Column(Text, nullable=False)


class User(Base):
    __tablename__ = "users"

    uuid = Column(String, primary_key=True, default=lambda: str(uuid.uuid4()))
    username = Column(String, unique=True, index=True, nullable=False)
    password = Column(String, nullable=False)  # bcrypt hash
    created_at = Column(DateTime, default=datetime.now)
    last_login = Column(DateTime, nullable=True)
    nickname = Column(String, default="你")
    description = Column(Text, default="")
    context_summary = Column(Text, default="")
    context_memory_count = Column(Integer, default=0)
    all_memory_count = Column(Integer, default=0)
    auth_token = Column(String, nullable=True)
    preferences = Column(Text, default="{}")
    affection_score = Column(Integer, default=0)
    affection_total_gained = Column(Integer, default=0)

    # Relationships
    invite_code = relationship("InviteCode", uselist=False, back_populates="user")
    conversations = relationship("Conversation", back_populates="user", cascade="all, delete-orphan")
    knowledge_buffers = relationship("KnowledgeBuffer", back_populates="user", cascade="all, delete-orphan")
    memory_records = relationship("MemoryRecord", back_populates="user", cascade="all, delete-orphan")
    memory_update_records = relationship("MemoryUpdateRecord", back_populates="user", cascade="all, delete-orphan")
    affection_logs = relationship("AffectionLog", back_populates="user", cascade="all, delete-orphan")
    conversation_contexts = relationship("ConversationContext", back_populates="user", cascade="all, delete-orphan")
    dynamic_posts = relationship("DynamicPost", back_populates="owner_user", cascade="all, delete-orphan")
    dynamic_comments = relationship("DynamicComment", back_populates="owner_user", cascade="all, delete-orphan")
    dynamic_read_state = relationship(
        "DynamicReadState", back_populates="user", uselist=False, cascade="all, delete-orphan"
    )


class ChatAvatar(Base):
    __tablename__ = "chat_avatars"

    user_id = Column(String, ForeignKey("users.uuid", ondelete="CASCADE"), primary_key=True)
    side = Column(String, primary_key=True)
    image = Column(Text, nullable=True)


class InviteCode(Base):
    __tablename__ = "invite_codes"

    code = Column(String, primary_key=True)
    is_used = Column(Boolean, default=False)
    disabled = Column(Boolean, nullable=False, default=False, server_default=text("0"))
    created_at = Column(DateTime, default=datetime.now)
    used_at = Column(DateTime, nullable=True)
    user_id = Column(String, ForeignKey("users.uuid"), nullable=True, unique=True)

    user = relationship("User", back_populates="invite_code")


class Conversation(Base):
    __tablename__ = "conversations"

    uuid = Column(String, primary_key=True, default=lambda: str(uuid.uuid4()))
    user_id = Column(String, ForeignKey("users.uuid"), nullable=False)
    character_id = Column(String, nullable=False, default="luotianyi", server_default="luotianyi", index=True)
    timestamp = Column(DateTime, default=datetime.now)
    # 每个 (user_id, character_id) 内单调递增的消息顺序；允许缺口，不要求连续。
    index = Column("index", Integer, nullable=True)
    source = Column(String, nullable=False)  # 'user' or 'agent'
    type = Column(String, nullable=False)  # 'text' or 'audio' or 'image'
    content = Column(Text, nullable=False)
    meta_data = Column(Text, nullable=True)

    user = relationship("User", back_populates="conversations")

    __table_args__ = (
        Index(
            "uq_conversations_user_character_index",
            "user_id",
            "character_id",
            "index",
            unique=True,
            sqlite_where=text('"index" IS NOT NULL'),
        ),
    )


class ChatHistoryState(Base):
    """用户可见历史的版本与提交序号，不依赖认知处理进度。"""

    __tablename__ = "chat_history_states"
    user_id = Column(String, ForeignKey("users.uuid"), primary_key=True)
    character_id = Column(String, primary_key=True)
    epoch = Column(String, nullable=False)
    latest_index = Column(Integer, nullable=False, default=0)


class ChatHistoryMessage(Base):
    """接纳后立即可查询的原始消息；理解结果仍存入 Conversation。"""

    __tablename__ = "chat_history_messages"
    uuid = Column(String, primary_key=True)
    user_id = Column(String, ForeignKey("users.uuid"), nullable=False)
    character_id = Column(String, nullable=False)
    epoch = Column(String, nullable=False)
    index = Column(Integer, nullable=False)
    timestamp = Column(DateTime, nullable=False)
    source = Column(String, nullable=False)
    type = Column(String, nullable=False)
    content = Column(Text, nullable=False)
    meta_data = Column(Text, nullable=False, default="{}")
    client_request_id = Column(String, nullable=True)
    __table_args__ = (UniqueConstraint("user_id", "character_id", "index", name="uq_chat_history_index"),)


class ChatSubmission(Base):
    """跨连接与重启保留的接纳回执；旧版本回执防止迟到输入复活。"""

    __tablename__ = "chat_submissions"
    user_id = Column(String, ForeignKey("users.uuid"), primary_key=True)
    character_id = Column(String, primary_key=True)
    epoch = Column(String, primary_key=True)
    request_id = Column(String, primary_key=True)
    message_uuid = Column(String, nullable=False, unique=True)
    index = Column(Integer, nullable=False)
    fingerprint = Column(String, nullable=False)


class ChatRound(Base):
    """聊天轮次及其正式材料，结束后即为记忆写入的冻结输入。"""

    __tablename__ = "chat_rounds"
    round_id = Column(String, primary_key=True)
    character_id = Column(String, nullable=False)
    user_id = Column(String, ForeignKey("users.uuid"), nullable=False)
    kind = Column(String, nullable=False)
    status = Column(String, nullable=False)
    memory_write_state = Column(String, nullable=False)
    occurred_at = Column(String, nullable=False)
    materials_json = Column(Text, nullable=False)
    __table_args__ = (Index("ix_chat_rounds_recovery", "character_id", "memory_write_state", "user_id"),)


class ConversationContext(Base):
    __tablename__ = "conversation_contexts"

    id = Column(Integer, primary_key=True, autoincrement=True)
    user_id = Column(String, ForeignKey("users.uuid"), nullable=False)
    character_id = Column(String, nullable=False, default="luotianyi", server_default="luotianyi")
    context_summary = Column(Text, default="")
    context_memory_count = Column(Integer, default=0)
    maintenance_entry_id = Column(String, nullable=True)
    updated_at = Column(DateTime, default=datetime.now, onupdate=datetime.now)

    user = relationship("User", back_populates="conversation_contexts")

    __table_args__ = (UniqueConstraint("user_id", "character_id", name="uq_conversation_context_user_character"),)


class CognitiveMaintenanceBatch(Base):
    __tablename__ = "cognitive_maintenance_batches"

    maintenance_id = Column(String, primary_key=True)
    user_id = Column(String, ForeignKey("users.uuid"), nullable=False)
    character_id = Column(String, nullable=False)
    previous_progress_key = Column(String, nullable=False)
    previous_entry_id = Column(String, nullable=True)
    target_entry_id = Column(String, nullable=False)
    covered_entry_ids = Column(Text, nullable=False)
    maintained_entry_ids = Column(Text, nullable=False)
    candidates = Column(Text, nullable=False)
    proposed_profile = Column(Text, nullable=True)
    input_digest = Column(String, nullable=False)
    compaction_previous_summary = Column(Text, nullable=True)
    compaction_covered_entry_ids = Column(Text, nullable=False, default="[]")
    compaction_summary = Column(Text, nullable=True)
    compaction_expected_count = Column(Integer, nullable=True)
    created_at = Column(DateTime, nullable=False, default=datetime.now)

    __table_args__ = (
        UniqueConstraint(
            "user_id",
            "character_id",
            "previous_progress_key",
            name="uq_cognitive_maintenance_batch_predecessor",
        ),
    )


class CallSession(Base):
    """Durable privacy-allowlisted lifecycle facts for one realtime call."""

    __tablename__ = "call_sessions"

    call_id = Column(String, primary_key=True)
    client_request_id = Column(String, nullable=False, unique=True)
    user_id = Column(String, nullable=False, index=True)
    character_id = Column(String, nullable=False)
    state = Column(String, nullable=False)
    outcome = Column(String, nullable=True)
    end_reason = Column(String, nullable=True)
    requested_at = Column(DateTime, nullable=False)
    connected_at = Column(DateTime, nullable=True)
    disconnected_at = Column(DateTime, nullable=True)
    ended_at = Column(DateTime, nullable=True)
    active_duration_ms = Column(Integer, nullable=False, default=0, server_default="0")
    summary_status = Column(String, nullable=False, default="pending", server_default="pending")
    maintenance_status = Column(String, nullable=False, default="pending", server_default="pending")
    conversation_id = Column(String, nullable=True)
    maintenance_turn_seq = Column(Integer, nullable=False, default=0, server_default="0")
    settlement_input_digest = Column(String, nullable=True)
    created_at = Column(DateTime, nullable=False)
    updated_at = Column(DateTime, nullable=False)

    __table_args__ = (
        CheckConstraint("active_duration_ms >= 0", name="ck_call_sessions_active_duration_nonnegative"),
        CheckConstraint("maintenance_turn_seq >= 0", name="ck_call_sessions_maintenance_turn_seq_nonnegative"),
        CheckConstraint(
            "state IN ('preparing', 'ringing', 'active', 'reconnecting', 'ending', 'declined', 'ended', 'failed')",
            name="ck_call_sessions_state",
        ),
        CheckConstraint(
            "outcome IS NULL OR outcome IN ('connected', 'cancelled_before_answer', 'declined')",
            name="ck_call_sessions_outcome",
        ),
        CheckConstraint(
            "end_reason IS NULL OR end_reason IN "
            "('user_hangup', 'agent_hangup', 'declined', 'setup_timeout', 'time_limit', "
            "'provider_failed', 'recovery_timeout', 'system_failure')",
            name="ck_call_sessions_end_reason",
        ),
        CheckConstraint(
            "summary_status IN ('pending', 'succeeded', 'failed')",
            name="ck_call_sessions_summary_status",
        ),
        CheckConstraint(
            "maintenance_status IN ('pending', 'succeeded', 'failed')",
            name="ck_call_sessions_maintenance_status",
        ),
        Index("ix_call_sessions_stale", "state", "updated_at"),
    )


class CallMaintenanceBatch(Base):
    """Privacy-allowlisted frozen call maintenance results, never raw dialogue input."""

    __tablename__ = "call_maintenance_batches"

    maintenance_id = Column(String, primary_key=True)
    call_id = Column(String, nullable=False, index=True)
    user_id = Column(String, nullable=False, index=True)
    character_id = Column(String, nullable=False)
    previous_turn_seq = Column(Integer, nullable=False)
    target_turn_seq = Column(Integer, nullable=False)
    # Nullable only for pre-migration legacy rows whose original snapshot is unavailable.
    # New repository writes require a real SHA-256 digest.
    settlement_input_digest = Column(String, nullable=True)
    candidates = Column(Text, nullable=False)
    proposed_profile = Column(Text, nullable=True)
    status = Column(String, nullable=False, default="frozen", server_default="frozen")
    created_at = Column(DateTime, nullable=False, default=datetime.now)
    updated_at = Column(DateTime, nullable=False, default=datetime.now)

    __table_args__ = (
        UniqueConstraint(
            "call_id",
            "user_id",
            "character_id",
            "previous_turn_seq",
            "target_turn_seq",
            name="uq_call_maintenance_batch_range",
        ),
        CheckConstraint("previous_turn_seq >= 0", name="ck_call_maintenance_previous_nonnegative"),
        CheckConstraint("target_turn_seq > previous_turn_seq", name="ck_call_maintenance_target_after_previous"),
        CheckConstraint("status IN ('frozen', 'completed')", name="ck_call_maintenance_status"),
    )


# ————————————
# 记忆表
# ————————————


class MemoryRecord(Base):
    """
    不使用
    """

    __tablename__ = "memory_records"

    uuid = Column(String, primary_key=True, default=lambda: str(uuid.uuid4()))
    user_id = Column(String, ForeignKey("users.uuid"), nullable=False)
    type = Column(String, default="text")
    content = Column(Text, nullable=False)
    meta_data = Column(Text, nullable=True)
    created_at = Column(DateTime, default=datetime.now)

    user = relationship("User", back_populates="memory_records")


class MemoryUpdateRecord(Base):
    """
    不使用
    """

    __tablename__ = "memory_update_records"
    update_cmd_uuid = Column(String, primary_key=True, default=lambda: str(uuid.uuid4()))
    user_id = Column(String, ForeignKey("users.uuid"), nullable=False)
    update_command = Column(Text, nullable=False)  # JSON serialized MemoryUpdateCommand
    created_at = Column(DateTime, default=datetime.now)

    user = relationship("User", back_populates="memory_update_records")


class AgentMemoryRecord(Base):
    """Canonical memory record for the cognitive runtime.

    The existing memory_records table is preserved as a legacy table. This
    table is the new source of truth that vector chunks and graph edges can
    point back to.
    """

    __tablename__ = "agent_memory_records"

    id = Column(String, primary_key=True, default=lambda: str(uuid.uuid4()))
    owner_character_id = Column(String, nullable=False, index=True)
    subject_user_id = Column(String, nullable=True, index=True)
    memory_type = Column(String, nullable=False, index=True)
    visibility = Column(String, nullable=False, index=True)
    source = Column(String, nullable=False, index=True)
    content = Column(Text, nullable=False)
    summary = Column(Text, nullable=True)
    importance = Column(Float, default=0.5)
    confidence = Column(Float, default=1.0)
    emotional_valence = Column(Float, nullable=True)
    happened_at = Column(DateTime, nullable=True)
    created_at = Column(DateTime, default=datetime.now, index=True)
    last_accessed_at = Column(DateTime, nullable=True)
    meta_data = Column(Text, nullable=True)

    chunks = relationship("MemoryChunkRecord", back_populates="memory", cascade="all, delete-orphan")
    outgoing_edges = relationship(
        "MemoryEdgeRecord",
        back_populates="from_memory",
        cascade="all, delete-orphan",
        foreign_keys="MemoryEdgeRecord.from_memory_id",
    )
    incoming_edges = relationship(
        "MemoryEdgeRecord",
        back_populates="to_memory",
        cascade="all, delete-orphan",
        foreign_keys="MemoryEdgeRecord.to_memory_id",
    )


class MemoryChunkRecord(Base):
    """Vector index projection for a canonical memory."""

    __tablename__ = "memory_chunks"

    id = Column(String, primary_key=True, default=lambda: str(uuid.uuid4()))
    memory_record_id = Column(String, ForeignKey("agent_memory_records.id"), nullable=False, index=True)
    chunk_text = Column(Text, nullable=False)
    chunk_type = Column(String, default="content")
    embedding_id = Column(String, nullable=True, index=True)
    created_at = Column(DateTime, default=datetime.now)
    meta_data = Column(Text, nullable=True)

    memory = relationship("AgentMemoryRecord", back_populates="chunks")

    __table_args__ = (UniqueConstraint("embedding_id", name="uq_memory_chunk_embedding_id"),)


class MemoryEdgeRecord(Base):
    """Graph projection between canonical memory records."""

    __tablename__ = "memory_edges"

    id = Column(String, primary_key=True, default=lambda: str(uuid.uuid4()))
    from_memory_id = Column(String, ForeignKey("agent_memory_records.id"), nullable=False, index=True)
    to_memory_id = Column(String, ForeignKey("agent_memory_records.id"), nullable=False, index=True)
    relation_type = Column(String, nullable=False, index=True)
    weight = Column(Float, default=1.0)
    created_at = Column(DateTime, default=datetime.now)
    meta_data = Column(Text, nullable=True)

    from_memory = relationship(
        "AgentMemoryRecord",
        back_populates="outgoing_edges",
        foreign_keys=[from_memory_id],
    )
    to_memory = relationship(
        "AgentMemoryRecord",
        back_populates="incoming_edges",
        foreign_keys=[to_memory_id],
    )


class KnowledgeBuffer(Base):
    __tablename__ = "knowledge_buffers"

    uuid = Column(String, primary_key=True, default=lambda: str(uuid.uuid4()))
    user_id = Column(String, ForeignKey("users.uuid"), nullable=False)
    content = Column(Text, nullable=False)
    created_at = Column(DateTime, default=datetime.now)

    user = relationship("User", back_populates="knowledge_buffers")


class AffectionLog(Base):
    __tablename__ = "affection_logs"

    uuid = Column(String, primary_key=True, default=lambda: str(uuid.uuid4()))
    user_id = Column(String, ForeignKey("users.uuid"), nullable=False)
    delta = Column(Integer, nullable=False)
    score_after = Column(Integer, nullable=False)
    reason = Column(String, nullable=False)
    created_at = Column(DateTime, default=datetime.now)

    user = relationship("User", back_populates="affection_logs")


# ————————————
# 事件表
# ————————————


class Event(Base):
    """统一事件管理系统：存储所有类型的事件（包括用户生日/纪念日）。"""

    __tablename__ = "events"

    id = Column(String, primary_key=True, default=lambda: str(uuid.uuid4()))
    character = Column(String, nullable=False, default="luotianyi", server_default="luotianyi", index=True)
    event_type = Column(
        String, nullable=False, index=True
    )  # concert / livestream / holiday / birthday / anniversary / travel / new_song / dynamic / general
    title = Column(String, nullable=False)  # 事件标题
    description = Column(Text, default="")  # 事件描述

    # 用户关联（针对 birthday / anniversary 等个人事件）
    user_id = Column(String, nullable=True, index=True)  # 关联的用户 UUID

    # 日期相关
    date_type = Column(String, default="solar")  # solar / lunar
    date_mmdd = Column(String, nullable=True)  # MM-DD（用于周期性事件）
    start_datetime = Column(DateTime, nullable=True)  # 开始日期时间（非周期性事件）
    end_datetime = Column(DateTime, nullable=True)  # 结束日期时间
    duration_minutes = Column(Integer, nullable=True)  # 持续时间（分钟）

    # 触发条件
    trigger_conditions = Column(Text, default="[]")  # JSON list of trigger strings
    is_recurring = Column(Boolean, default=False)  # 是否周期性（每年重复）
    is_personal = Column(Boolean, default=False)  # 是否仅对特定用户有意义
    target_user_id = Column(String, nullable=True, index=True)  # 如果 is_personal，关联的用户 UUID

    # 来源信息
    source = Column(String, default="")  # bilibili / system / user / citywalk / song_learner
    source_url = Column(String, default="")
    source_platform = Column(String, default="")

    # 状态
    is_active = Column(Boolean, default=True)  # 是否活跃
    created_at = Column(DateTime, default=datetime.now)
    updated_at = Column(DateTime, default=datetime.now, onupdate=datetime.now)


class EventNotification(Base):
    """事件通知记录：记录哪些事件已经通知过哪些用户。"""

    __tablename__ = "event_notifications"

    id = Column(Integer, primary_key=True, autoincrement=True)
    event_id = Column(String, ForeignKey("events.id"), nullable=False, index=True)
    user_id = Column(String, nullable=False, index=True)
    character_id = Column(String, nullable=False, default="luotianyi", server_default="luotianyi", index=True)
    trigger_key = Column(String, nullable=False)  # 触发的条件名称，如 "day_of_event", "1_day_before"
    notified_at = Column(DateTime, default=datetime.now)

    __table_args__ = (
        # 同一事件同一用户同一角色的同一触发条件不重复通知
        UniqueConstraint("event_id", "user_id", "character_id", "trigger_key", name="uq_event_notification"),
    )


class DynamicPost(Base):
    __tablename__ = "dynamic_posts"

    id = Column(String, primary_key=True, default=lambda: str(uuid.uuid4()))
    author_type = Column(String, nullable=False, index=True)  # user / agent / system
    author_id = Column(String, nullable=False, index=True)
    owner_user_id = Column(String, ForeignKey("users.uuid"), nullable=True, index=True)
    visibility = Column(String, nullable=False, default="private", server_default="private", index=True)
    content = Column(Text, nullable=False)
    image_refs = Column(Text, nullable=True)
    source_type = Column(String, nullable=False, default="user_post", server_default="user_post", index=True)
    source_id = Column(String, nullable=True)
    allow_comment = Column(Boolean, nullable=False, default=True, server_default=text("1"))
    memory_policy = Column(String, nullable=False, default="candidate", server_default="candidate")
    memory_status = Column(String, nullable=False, default="pending", server_default="pending", index=True)
    memory_error = Column(Text, nullable=True)
    reply_status = Column(String, nullable=False, default="pending", server_default="pending", index=True)
    reply_error = Column(Text, nullable=True)
    status = Column(String, nullable=False, default="published", server_default="published", index=True)
    created_at = Column(DateTime, default=datetime.now, index=True)
    updated_at = Column(DateTime, default=datetime.now, onupdate=datetime.now)

    owner_user = relationship("User", back_populates="dynamic_posts")
    comments = relationship("DynamicComment", back_populates="dynamic_post", cascade="all, delete-orphan")

    __table_args__ = (
        Index(
            "uq_dynamic_posts_diary_source",
            "owner_user_id",
            "author_id",
            "source_type",
            "source_id",
            unique=True,
            sqlite_where=text("source_type = 'diary' AND source_id IS NOT NULL"),
        ),
    )


class DynamicComment(Base):
    __tablename__ = "dynamic_comments"

    id = Column(String, primary_key=True, default=lambda: str(uuid.uuid4()))
    dynamic_id = Column(String, ForeignKey("dynamic_posts.id"), nullable=False, index=True)
    author_type = Column(String, nullable=False, index=True)  # user / agent / system
    author_id = Column(String, nullable=False, index=True)
    owner_user_id = Column(String, ForeignKey("users.uuid"), nullable=False, index=True)
    parent_comment_id = Column(String, ForeignKey("dynamic_comments.id"), nullable=True, index=True)
    content = Column(Text, nullable=False)
    memory_policy = Column(String, nullable=False, default="candidate", server_default="candidate")
    memory_status = Column(String, nullable=False, default="pending", server_default="pending", index=True)
    memory_error = Column(Text, nullable=True)
    reply_status = Column(String, nullable=False, default="pending", server_default="pending", index=True)
    reply_error = Column(Text, nullable=True)
    status = Column(String, nullable=False, default="published", server_default="published", index=True)
    created_at = Column(DateTime, default=datetime.now, index=True)
    updated_at = Column(DateTime, default=datetime.now, onupdate=datetime.now)

    dynamic_post = relationship("DynamicPost", back_populates="comments")
    owner_user = relationship("User", back_populates="dynamic_comments")
    parent_comment = relationship("DynamicComment", remote_side=[id], backref="child_comments")


class DynamicReadState(Base):
    __tablename__ = "dynamic_read_states"

    user_id = Column(String, ForeignKey("users.uuid"), primary_key=True)
    last_read_dynamic_at = Column(DateTime, nullable=True)
    last_read_comment_at = Column(DateTime, nullable=True)
    updated_at = Column(DateTime, default=datetime.now, onupdate=datetime.now)

    user = relationship("User", back_populates="dynamic_read_state")


# ————————————
# 协议表
# ————————————


class AgreementVersion(Base):
    __tablename__ = "agreement_versions"

    version = Column(String, primary_key=True)
    title = Column(String, nullable=False)
    format = Column(String, nullable=False)
    content_json = Column(Text, nullable=False)
    content_sha256 = Column(String, nullable=False)
    created_at = Column(String, nullable=False)


class AgreementSignature(Base):
    """账号对某个协议版本的首次成功签署；重复同意不新增记录，也不覆盖首次时间。"""

    __tablename__ = "agreement_signatures"

    id = Column(Integer, primary_key=True, autoincrement=True)
    user_uuid = Column(String, ForeignKey("users.uuid"), nullable=False)
    agreement_version = Column(String, ForeignKey("agreement_versions.version"), nullable=False)
    accepted_at = Column(String, nullable=False)

    __table_args__ = (UniqueConstraint("user_uuid", "agreement_version", name="uq_agreement_signature_user_version"),)


class RegistrationRequest(Base):
    """已成功注册请求的结果，用于响应丢失后按同一请求 ID 恢复原结果。"""

    __tablename__ = "registration_requests"

    registration_request_id = Column(String, primary_key=True)
    user_uuid = Column(String, ForeignKey("users.uuid"), nullable=False)
    # 原注册密码的指纹（HMAC，非明文）：账号重置改密后仍能核验"原操作"。
    password_fingerprint = Column(String, nullable=True)
    agreement_version = Column(String, ForeignKey("agreement_versions.version"), nullable=False)
    response_json = Column(Text, nullable=False)
    created_at = Column(String, nullable=False)


# Database URL
SessionLocal = None
engine = None


def init_sql_db(db_folder: str = None, db_file: str = None) -> sessionmaker:
    """Initialize database tables"""
    global engine, SessionLocal
    DATABASE_URL = f"sqlite:///{os.path.join(db_folder, db_file)}"

    schema_version = guard_version(os.path.join(db_folder, db_file), "main")

    # Create engine and session factory globally
    if not os.path.exists(db_folder):
        os.makedirs(db_folder, exist_ok=True)

    engine = create_engine(
        DATABASE_URL,
        hide_parameters=True,
        connect_args={"check_same_thread": False, "timeout": 30},
    )

    # 2. 注册监听器：在每个连接建立时执行 WAL 开启指令
    @event.listens_for(engine, "connect")
    def set_sqlite_pragma(dbapi_connection, connection_record):
        cursor = dbapi_connection.cursor()
        # 开启 WAL 模式
        cursor.execute("PRAGMA journal_mode=WAL")
        # 建议同时开启：同步模式设为 NORMAL，能显著提升写入速度且保证断电安全
        cursor.execute("PRAGMA synchronous=NORMAL")
        # 建议同时设置：忙等待超时时间（毫秒），防止并发写入时立刻报错
        cursor.execute("PRAGMA busy_timeout=15000")
        cursor.close()

    SessionLocal = sessionmaker(autocommit=False, autoflush=False, bind=engine)
    if schema_version == 0:
        Base.metadata.create_all(bind=engine)
        _migrate_sqlite_schema(engine)
        with engine.begin() as connection:
            stamp(connection.connection.driver_connection, "main")
    # Additive tables must also be created for existing schema-1 installations.
    # 契约版本未变时仍要为既有库补加列；只跑本项加列迁移，避免重放其它一次性升级。
    _migrate_conversation_index_schema(engine)
    # 既有 schema 1 数据库也需要补建新增表。
    Base.metadata.create_all(
        bind=engine,
        tables=[
            InteractionPreference.__table__,
            PreferenceReceipt.__table__,
            AgreementVersion.__table__,
            AgreementSignature.__table__,
            RegistrationRequest.__table__,
            ChatAvatar.__table__,
            ChatHistoryState.__table__,
            ChatHistoryMessage.__table__,
            ChatSubmission.__table__,
            ChatRound.__table__,
        ],
    )
    with engine.begin() as connection:
        _migrate_registration_schema(connection)
    from src.infrastructure.persistence.chat_history import migrate_chat_history

    migrate_chat_history(SessionLocal)
    return SessionLocal


def _migrate_sqlite_schema(db_engine: Engine) -> None:
    """Apply additive migrations for existing SQLite databases."""
    with db_engine.begin() as connection:
        _migrate_conversation_schema(connection)
        _migrate_event_schema(connection)
        _migrate_notification_schema(connection)
        _migrate_dynamic_schema(connection)
        _migrate_invite_schema(connection)
        _migrate_memory_chunk_schema(connection)
        _migrate_call_session_schema(connection)
        _migrate_call_maintenance_schema(connection)
        _migrate_registration_schema(connection)


def _table_columns(connection, table_name: str) -> set[str]:
    return {row[1] for row in connection.exec_driver_sql(f"PRAGMA table_info({table_name})").fetchall()}


def _migrate_registration_schema(connection) -> None:
    columns = _table_columns(connection, "registration_requests")
    if columns and "password_fingerprint" not in columns:
        connection.exec_driver_sql("ALTER TABLE registration_requests ADD COLUMN password_fingerprint VARCHAR")


def _migrate_call_session_schema(connection) -> None:
    columns = _table_columns(connection, "call_sessions")
    if "status" in columns and "state" not in columns:
        if connection.exec_driver_sql("SELECT 1 FROM call_sessions LIMIT 1").first() is not None:
            raise RuntimeError("Legacy call_sessions contains records; explicit data migration is required")
        # 旧版通话表没有可可靠换算的生命周期语义；仅自动升级空表。
        connection.exec_driver_sql("DROP TABLE call_sessions")
        CallSession.__table__.create(connection)
        return
    if columns and "settlement_input_digest" not in columns:
        connection.exec_driver_sql("ALTER TABLE call_sessions ADD COLUMN settlement_input_digest VARCHAR")


def _migrate_call_maintenance_schema(connection) -> None:
    """Add the digest fence without inventing input identity for historical rows."""
    columns = _table_columns(connection, "call_maintenance_batches")
    if columns and "settlement_input_digest" not in columns:
        connection.exec_driver_sql("ALTER TABLE call_maintenance_batches ADD COLUMN settlement_input_digest VARCHAR")


def _migrate_memory_chunk_schema(connection) -> None:
    """Add the partial unique embedding index without rewriting historic chunks."""
    columns = _table_columns(connection, "memory_chunks")
    if not columns or "embedding_id" not in columns:
        return
    duplicates = connection.exec_driver_sql("""
        SELECT embedding_id, COUNT(*) AS occurrences
        FROM memory_chunks
        WHERE embedding_id IS NOT NULL
        GROUP BY embedding_id
        HAVING COUNT(*) > 1
        LIMIT 10
        """).fetchall()
    if duplicates:
        identities = ", ".join(f"{row[0]!r} ({row[1]})" for row in duplicates)
        raise RuntimeError(f"memory_chunks contains duplicate non-null embedding_id values: {identities}")
    connection.exec_driver_sql("""
        CREATE UNIQUE INDEX IF NOT EXISTS uq_memory_chunk_embedding_id
        ON memory_chunks(embedding_id)
        WHERE embedding_id IS NOT NULL
        """)


def _migrate_conversation_schema(connection) -> None:
    if "character_id" not in _table_columns(connection, "conversations"):
        connection.exec_driver_sql(
            "ALTER TABLE conversations ADD COLUMN character_id VARCHAR NOT NULL DEFAULT 'luotianyi'"
        )
    connection.exec_driver_sql(
        "CREATE INDEX IF NOT EXISTS ix_conversations_character_id ON conversations (character_id)"
    )
    context_columns = _table_columns(connection, "conversation_contexts")
    if context_columns and "maintenance_entry_id" not in context_columns:
        connection.exec_driver_sql("ALTER TABLE conversation_contexts ADD COLUMN maintenance_entry_id VARCHAR")


def _migrate_conversation_index_schema(db_engine: Engine) -> None:
    """Add the per-(user, character) message sequence to existing databases.

    The schema contract version intentionally stays unchanged: bumping it would
    make ``guard_version`` reject every existing version-1 database before this
    additive migration can run.  Legacy rows keep their old observable order by
    being numbered ``timestamp, uuid``; gaps are allowed and never repaired.
    """
    with db_engine.begin() as connection:
        columns = _table_columns(connection, "conversations")
        if not columns:
            return
        if "index" not in columns:
            connection.exec_driver_sql('ALTER TABLE conversations ADD COLUMN "index" INTEGER')
        connection.exec_driver_sql("""
            WITH missing AS (
                SELECT uuid, user_id, character_id,
                       ROW_NUMBER() OVER (
                           PARTITION BY user_id, character_id
                           ORDER BY timestamp, uuid
                       ) AS offset
                FROM conversations
                WHERE "index" IS NULL
            ),
            base AS (
                SELECT user_id, character_id, MAX("index") AS current
                FROM conversations
                WHERE "index" IS NOT NULL
                GROUP BY user_id, character_id
            )
            UPDATE conversations
            SET "index" = (
                SELECT COALESCE(base.current, 0) + missing.offset
                FROM missing
                LEFT JOIN base
                  ON base.user_id = missing.user_id
                 AND base.character_id = missing.character_id
                WHERE missing.uuid = conversations.uuid
            )
            WHERE "index" IS NULL
            """)
        connection.exec_driver_sql(
            "CREATE UNIQUE INDEX IF NOT EXISTS uq_conversations_user_character_index "
            'ON conversations (user_id, character_id, "index") WHERE "index" IS NOT NULL'
        )


def _migrate_event_schema(connection) -> None:
    if "character" not in _table_columns(connection, "events"):
        connection.exec_driver_sql("ALTER TABLE events ADD COLUMN character VARCHAR NOT NULL DEFAULT 'luotianyi'")
    connection.exec_driver_sql("CREATE INDEX IF NOT EXISTS ix_events_character ON events (character)")


def _migrate_notification_schema(connection) -> None:
    columns = _table_columns(connection, "event_notifications")
    if columns and "character_id" not in columns:
        connection.exec_driver_sql("ALTER TABLE event_notifications RENAME TO event_notifications_legacy")
        connection.exec_driver_sql("""
                CREATE TABLE event_notifications (
                    id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
                    event_id VARCHAR NOT NULL,
                    user_id VARCHAR NOT NULL,
                    character_id VARCHAR DEFAULT 'luotianyi' NOT NULL,
                    trigger_key VARCHAR NOT NULL,
                    notified_at DATETIME,
                    FOREIGN KEY(event_id) REFERENCES events (id),
                    CONSTRAINT uq_event_notification UNIQUE (event_id, user_id, character_id, trigger_key)
                )
                """)
        if "notified_at" in columns:
            connection.exec_driver_sql("""
                    INSERT INTO event_notifications (id, event_id, user_id, character_id, trigger_key, notified_at)
                    SELECT id, event_id, user_id, 'luotianyi', trigger_key, notified_at
                    FROM event_notifications_legacy
                    """)
        else:
            connection.exec_driver_sql("""
                    INSERT INTO event_notifications (id, event_id, user_id, character_id, trigger_key)
                    SELECT id, event_id, user_id, 'luotianyi', trigger_key
                    FROM event_notifications_legacy
                    """)
        connection.exec_driver_sql("DROP TABLE event_notifications_legacy")
        columns = _table_columns(connection, "event_notifications")
    if columns:
        for name, column in (
            ("character_id", "character_id"),
            ("event_id", "event_id"),
            ("user_id", "user_id"),
        ):
            connection.exec_driver_sql(
                f"CREATE INDEX IF NOT EXISTS ix_event_notifications_{name} ON event_notifications ({column})"
            )


def _migrate_dynamic_schema(connection) -> None:
    post_columns = _table_columns(connection, "dynamic_posts")
    if post_columns:
        if "memory_error" not in post_columns:
            connection.exec_driver_sql("ALTER TABLE dynamic_posts ADD COLUMN memory_error TEXT")
        if "reply_error" not in post_columns:
            connection.exec_driver_sql("ALTER TABLE dynamic_posts ADD COLUMN reply_error TEXT")
        duplicate_diaries = connection.exec_driver_sql("""
                SELECT owner_user_id, author_id, source_type, source_id, COUNT(*) AS duplicate_count
                FROM dynamic_posts
                WHERE source_type = 'diary' AND source_id IS NOT NULL
                GROUP BY owner_user_id, author_id, source_type, source_id
                HAVING COUNT(*) > 1
                LIMIT 10
                """).fetchall()
        if duplicate_diaries:
            raise RuntimeError(
                "Cannot create diary idempotency index: duplicate diary source keys exist: " f"{duplicate_diaries}"
            )
        connection.exec_driver_sql("""
                CREATE UNIQUE INDEX IF NOT EXISTS uq_dynamic_posts_diary_source
                ON dynamic_posts (owner_user_id, author_id, source_type, source_id)
                WHERE source_type = 'diary' AND source_id IS NOT NULL
                """)
    comment_columns = _table_columns(connection, "dynamic_comments")
    if comment_columns:
        if "memory_error" not in comment_columns:
            connection.exec_driver_sql("ALTER TABLE dynamic_comments ADD COLUMN memory_error TEXT")
        if "reply_error" not in comment_columns:
            connection.exec_driver_sql("ALTER TABLE dynamic_comments ADD COLUMN reply_error TEXT")


def _migrate_invite_schema(connection) -> None:
    columns = _table_columns(connection, "invite_codes")
    if columns and "disabled" not in columns:
        connection.exec_driver_sql("ALTER TABLE invite_codes ADD COLUMN disabled BOOLEAN NOT NULL DEFAULT 0")
    connection.exec_driver_sql("""
            CREATE TABLE IF NOT EXISTS schema_migrations (
                name VARCHAR NOT NULL PRIMARY KEY,
                applied_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP
            )
            """)
    migration_name = "2026-08-22-enable-all-invite-codes"
    migration_claim = connection.exec_driver_sql(
        "INSERT OR IGNORE INTO schema_migrations (name) VALUES (?)",
        (migration_name,),
    )
    if migration_claim.rowcount == 1:
        connection.exec_driver_sql("UPDATE invite_codes SET disabled = 0")


def get_sql_db():  # Generator for FastAPI
    db = SessionLocal()
    try:
        yield db
    finally:
        db.close()


def get_sql_session():  # Direct session for scripts
    return SessionLocal()
