"""单个交互拥有的上下文及临时召回状态。"""

from typing import TYPE_CHECKING

from ._conversation_store import ConversationStore, DatabaseConversationStore
from ._lifecycle import _complete, _Lifecycle
from ._storage import _Storage
from .conversation_context import ConversationContext
from .memory_pool import CallMemoryPool
from .models import ContextIdentity, ConversationSnapshot, UserContextSnapshot
from .recalled_memory_context import RecalledMemoryContext
from .user_context import UserContext

if TYPE_CHECKING:
    from src.agent.memory.contracts import UserProfileSnapshot
    from src.infrastructure.persistence.database.services.conversation_service import ConversationService


class InteractionContext:
    """交互独有的用户资料、近期对话和召回记忆。"""

    def __init__(
        self,
        *,
        identity: ContextIdentity,
        database: "ConversationService",
        _conversation_store: ConversationStore | None = None,
        _profile: "UserProfileSnapshot | None",
    ) -> None:
        """使用画像快照及 database 中的偏好和对话初始化交互。

        异步代码应通过 ContextFactory.create 创建。
        """
        self._identity = identity
        self._state = _Lifecycle()
        storage = _Storage(database, identity)
        user_snapshot = storage.load_user(_profile)
        conversation_store = _conversation_store or DatabaseConversationStore(database, identity)
        conversation_snapshot, _ = conversation_store.load()
        self._user = UserContext(snapshot=user_snapshot, identity=identity, database=database)
        self._conversation = ConversationContext(
            snapshot=conversation_snapshot,
            identity=identity,
            _store=conversation_store,
        )
        self._recalled_memory = RecalledMemoryContext()
        self._call_memory = CallMemoryPool()
        for part in (self._user, self._conversation, self._recalled_memory, self._call_memory):
            part._state = self._state

    @property
    def identity(self) -> ContextIdentity:
        """返回上下文所属角色、交互和用户。"""
        return self._identity

    @property
    def user(self) -> UserContext:
        """返回用户画像与偏好上下文。"""
        return self._user

    @property
    def conversation(self) -> ConversationContext:
        """返回近期对话及总结上下文。"""
        return self._conversation

    @property
    def recalled_memory(self) -> RecalledMemoryContext:
        """返回按刺激归属管理的召回缓存。"""
        return self._recalled_memory

    @property
    def call_memory(self) -> CallMemoryPool:
        """返回当前交互独占、跨通话轮次复用的召回池。"""
        self._state.check()
        return self._call_memory

    async def close(self) -> None:
        """等待已开始的数据操作结束，清空内存并关闭上下文；重复调用无影响。"""
        await _complete(self._close())

    async def _close(self) -> None:
        async with self._state.lock:
            if self._state.closed:
                return
            self._recalled_memory.clear()
            self._state.closed = True
            self._conversation._close_store()
            self._user._snapshot = UserContextSnapshot()
            self._conversation._snapshot = ConversationSnapshot()
            self._call_memory._close()
