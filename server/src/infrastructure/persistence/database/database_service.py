import os
from typing import TYPE_CHECKING, Any, Dict, Optional

from sqlalchemy import inspect, text

from src.infrastructure.persistence.call_maintenance import SqlCallMaintenanceBatchRepository
from src.infrastructure.persistence.call_sessions import SqlCallSessionRepository
from src.infrastructure.persistence.chat_rounds import ChatRoundStore
from src.infrastructure.persistence.database.redis_buffer import RedisBuffer, get_redis_buffer, init_redis_buffer
from src.infrastructure.persistence.database.services.conversation_service import ConversationService
from src.infrastructure.persistence.database.services.credential_service import JWT_SECRET_ENV, CredentialService
from src.infrastructure.persistence.database.services.dynamic_store import DynamicStore
from src.infrastructure.persistence.database.services.event_store import EventStore
from src.infrastructure.persistence.database.services.user_store import UserStore
from src.infrastructure.persistence.database.sql_database import SessionLocal, get_sql_session, init_sql_db
from src.infrastructure.persistence.database.utils import (
    DEFAULT_MESSAGE_TOKEN_TTL_SECONDS,
    normalize_message_token_ttl_seconds,
)
from src.utils.logger import get_logger
from src.utils.server_paths import resolve_server_path

if TYPE_CHECKING:
    from sqlalchemy.orm import Session

    from src.infrastructure.models.service import LLMService


logger = get_logger("database")


class DatabaseManager:
    """
    数据库组件组合根，负责初始化基础设施和各数据库服务。

    - 内部持有 RedisBuffer (redis) 实例
    - 数据库服务方法自行创建 SessionLocal() 并通过 try/finally 确保关闭
    - 不再要求调用者传入 db 和 redis 参数
    """

    def __init__(self, config: Optional[Dict[str, Any]] = None) -> None:
        self.config = config or {}
        self.jwt_secret = os.environ.get(JWT_SECRET_ENV)
        self.message_token_ttl_seconds = normalize_message_token_ttl_seconds(
            self.config.get(
                "message_token_ttl_seconds",
                DEFAULT_MESSAGE_TOKEN_TTL_SECONDS,
            )
        )
        self._redis: Optional[RedisBuffer] = None
        self.event_store: Optional[EventStore] = None
        self.dynamic_store: Optional[DynamicStore] = None
        self.user_store: Optional[UserStore] = None
        self.credential_service: Optional[CredentialService] = None
        self.conversation_service: Optional[ConversationService] = None
        self.chat_rounds: Optional[ChatRoundStore] = None
        self.call_sessions: Optional[SqlCallSessionRepository] = None
        self.call_maintenance_batches: Optional[SqlCallMaintenanceBatchRepository] = None
        self.init_all_databases()

    def init_all_databases(self) -> None:
        """初始化所有数据库组件（SQL/Redis 缓存）。"""
        try:
            sql_sessions = init_sql_db(
                str(resolve_server_path(self.config.get("sql_db_folder", "data/database"))),
                self.config.get("sql_db_file", "luotianyi.db"),
            )
            init_redis_buffer(self.config.get("redis", {}))

            self.user_store = UserStore(
                config=self.config.get("user_store", {}),
                sql_session_factory=self.open_sql_session,
                redis_buffer=self._ensure_redis(),
            )
            self.event_store = EventStore(
                config=self.config.get("event_store", {}),
                sql_session_factory=self.open_sql_session,
                redis_buffer=self._ensure_redis(),
            )
            self.dynamic_store = DynamicStore(
                config=self.config.get("dynamic_store", {}),
                sql_session_factory=self.open_sql_session,
                redis_buffer=self._ensure_redis(),
                user_store=self.user_store,
            )
            self.credential_service = CredentialService(
                sql_session_factory=self.open_sql_session,
                redis_buffer=self._ensure_redis(),
                jwt_secret=self.jwt_secret,
                message_token_ttl_seconds=self.message_token_ttl_seconds,
            )
            self.conversation_service = ConversationService(
                sql_session_factory=self.open_sql_session,
                redis_buffer=self._ensure_redis(),
                user_store=self.user_store,
            )
            self.chat_rounds = ChatRoundStore(sql_sessions)
            self.call_sessions = SqlCallSessionRepository(self.open_sql_session)
            self.call_maintenance_batches = SqlCallMaintenanceBatchRepository(self.open_sql_session)
            logger.info("Main database initialized successfully.")
        except Exception as e:
            logger.error(f"Error initializing databases: {e}")
            raise

    def create_llm_modules(self, llm_service: "LLMService") -> None:
        if self.event_store is not None:
            self.event_store.create_llm_module(llm_service)

    def has_memory_source_data(self) -> bool:
        """判断业务库中是否已有需要保留的历史或迁移来源。"""
        sources = (
            "chat_rounds",
            "conversations",
            "chat_history_messages",
            "call_sessions",
            "agent_memory_records",
            "memory_records",
            "memory_update_records",
            "memory_chunks",
            "memory_edges",
            "memory_event_batches",
            "citywalk_reports",
            "dynamic_posts",
            "dynamic_comments",
        )
        with self.open_sql_session() as session:
            tables = set(inspect(session.connection()).get_table_names())
            return any(
                session.execute(text(f"SELECT 1 FROM {table} LIMIT 1")).first() is not None
                for table in sources
                if table in tables
            )

    def wire_dependencies(self, *, llm_service: "LLMService") -> None:
        """向数据库子模块派发外部依赖。"""
        self.create_llm_modules(llm_service)
        self.ensure_dependencies()

    def ensure_dependencies(self) -> None:
        """检查数据库管理器和子存储已经初始化。"""
        required = {
            "redis": self._ensure_redis(),
            "user_store": self.user_store,
            "event_store": self.event_store,
            "dynamic_store": self.dynamic_store,
            "credential_service": self.credential_service,
            "conversation_service": self.conversation_service,
            "chat_rounds": self.chat_rounds,
            "call_sessions": self.call_sessions,
            "call_maintenance_batches": self.call_maintenance_batches,
        }
        missing = [name for name, value in required.items() if value is None]
        if missing:
            raise RuntimeError(f"DatabaseManager dependencies are missing: {', '.join(missing)}")

    async def shutdown(self) -> None:
        """关闭数据库后台资源；当前内存 Redis 实现无需额外释放。"""
        return None

    # ── 内部工具 ─────────────────────────────────────────────

    def _ensure_redis(self) -> RedisBuffer:
        if self._redis is None:
            # 自动从 get_redis_buffer 获取已初始化的实例
            self._redis = get_redis_buffer()
        return self._redis

    def _new_session(self) -> "Session":
        """创建一个新的 SQL 会话。调用者负责关闭。"""
        try:
            return get_sql_session()
        except Exception:
            # fallback: 如果 sql db 还未初始化，尝试直接使用 SessionLocal
            if SessionLocal is not None:
                return SessionLocal()
            raise

    def open_sql_session(self) -> "Session":
        """Compatibility factory for legacy components not yet using manager methods."""
        return self._new_session()

    @staticmethod
    def init_all(config: Dict[str, Any]) -> None:
        """初始化主数据库组件（SQL/Redis 缓存）。"""
        try:
            init_sql_db(
                str(resolve_server_path(config.get("sql_db_folder", "data/database"))),
                config.get("sql_db_file", "luotianyi.db"),
            )
            init_redis_buffer(config.get("redis", {}))
            logger.info("Main database initialized successfully.")
        except Exception as e:
            logger.error(f"Error initializing databases: {e}")
            raise

    # ── 公共基础设施方法 ──────────────────────────────────────

    @property
    def redis(self) -> RedisBuffer:
        """便捷属性：直接访问 Redis 实例。"""
        return self._ensure_redis()

    def get_sql_session(self) -> "Session":
        """便捷属性：直接获取 SQLAlchemy Session 实例。"""
        return self._new_session()


# ============================================================================
# DatabaseManager singleton
# ============================================================================

_db_manager: Optional[DatabaseManager] = None


def get_database_manager() -> DatabaseManager:
    global _db_manager
    if _db_manager is None:
        _db_manager = DatabaseManager()
    return _db_manager


def set_default_database_manager(manager: DatabaseManager) -> None:
    global _db_manager
    _db_manager = manager
