"""Context 内部的持久/临时窗口实现，不向业务调用方导出。"""

from copy import deepcopy
from typing import TYPE_CHECKING, Protocol

from src.infrastructure.persistence.cognitive_maintenance import (
    CognitiveMaintenanceBatch,
    CognitiveMaintenanceBatchDraft,
)

from ._storage import _Storage
from .models import ContextIdentity, ConversationCompaction, ConversationEntry, ConversationSnapshot

if TYPE_CHECKING:
    from src.infrastructure.persistence.database.services.conversation_service import ConversationService


class ConversationStore(Protocol):
    """保存并读取一个对话上下文窗口的窄端口。"""

    def load(self) -> tuple[ConversationSnapshot, int]:
        """返回当前总结、未压缩条目及其窗口条目数。"""

    def append(self, entries: tuple[ConversationEntry, ...]) -> None:
        """追加正式对话条目。"""

    def append_round_reply(self, entries: tuple[ConversationEntry, ...], *, round_id: str) -> None:
        """在正式聊天事务中保存角色消息和轮次关系。"""

    def compact(self, compaction: ConversationCompaction) -> None:
        """仅当 compaction 覆盖当前连续前缀时替换总结。"""

    def close(self) -> None:
        """释放 Store 持有的交互内容；持久化 Store 可以为空操作。"""


class DatabaseConversationStore:
    """忠实包装现有 _Storage 的正式聊天对话持久化行为。"""

    def __init__(self, database: "ConversationService", identity: ContextIdentity) -> None:
        self._storage = _Storage(database, identity)

    def load(self) -> tuple[ConversationSnapshot, int]:
        return self._storage.load_conversation()

    def append(self, entries: tuple[ConversationEntry, ...]) -> None:
        self._storage.append(entries)

    def append_round_reply(self, entries: tuple[ConversationEntry, ...], *, round_id: str) -> None:
        self._storage.append(entries, round_id=round_id)

    def compact(self, compaction: ConversationCompaction) -> None:
        snapshot, count = self.load()
        keep = _validate_compaction(snapshot, count, compaction)
        self._storage.compact(compaction.summary, keep, count)

    def read_maintenance_progress(self) -> str | None:
        return self._storage.database.get_cognitive_maintenance_progress(
            self._storage.require_user(),
            character_id=self._storage.identity.character_id,
        )

    def load_cognitive_maintenance_batch(self, *, previous_progress: str | None) -> CognitiveMaintenanceBatch | None:
        return self._storage.database.load_cognitive_maintenance_batch(
            self._storage.require_user(),
            character_id=self._storage.identity.character_id,
            previous_progress=previous_progress,
        )

    def create_or_load_cognitive_maintenance_batch(
        self, *, previous_progress: str | None, draft: CognitiveMaintenanceBatchDraft
    ) -> CognitiveMaintenanceBatch:
        return self._storage.database.create_or_load_cognitive_maintenance_batch(
            self._storage.require_user(),
            character_id=self._storage.identity.character_id,
            previous_progress=previous_progress,
            draft=draft,
        )

    def commit_cognitive_maintenance(
        self,
        *,
        compaction: ConversationCompaction | None,
        expected_progress: str | None,
        new_progress: str,
        maintenance_id: str | None = None,
    ) -> bool:
        return self._storage.database.commit_cognitive_maintenance(
            self._storage.require_user(),
            character_id=self._storage.identity.character_id,
            compaction=compaction,
            expected_progress=expected_progress,
            new_progress=new_progress,
            maintenance_id=maintenance_id,
        )

    def close(self) -> None:
        """数据库事实不随交互 Context 关闭而删除。"""

    def require_user(self) -> str:
        """保留正式数据库对话对用户身份的既有要求。"""
        return self._storage.require_user()


class EphemeralCallConversationStore:
    """只保存一次呼叫工作窗口的内存 Store，不持有数据库引用。"""

    def __init__(self, seed: ConversationSnapshot | None = None) -> None:
        source = deepcopy(seed or ConversationSnapshot())
        entries = tuple(sorted(source.entries, key=lambda entry: entry.sort_key))
        self._base_snapshot = ConversationSnapshot(source.summary, entries)
        self._snapshot = ConversationSnapshot()

    def load(self) -> tuple[ConversationSnapshot, int]:
        combined = ConversationSnapshot(
            self._snapshot.summary if self._snapshot.summary.text else self._base_snapshot.summary,
            (*self._base_snapshot.entries, *self._snapshot.entries),
        )
        return combined, len(combined.entries)

    def load_working(self) -> ConversationSnapshot:
        """Return only content produced by this call, excluding read-only seed."""
        return self._snapshot

    def append(self, entries: tuple[ConversationEntry, ...]) -> None:
        if not entries:
            return
        merged = (*self._snapshot.entries, *entries)
        ordered_entries = tuple(sorted(merged, key=lambda entry: entry.sort_key))
        self._snapshot = ConversationSnapshot(self._snapshot.summary, ordered_entries)

    def append_round_reply(self, entries: tuple[ConversationEntry, ...], *, round_id: str) -> None:
        raise RuntimeError("通话工作窗口不能写入聊天轮次")

    def compact(self, compaction: ConversationCompaction) -> None:
        snapshot, count = self._snapshot, len(self._snapshot.entries)
        keep = _validate_compaction(snapshot, count, compaction)
        self._snapshot = ConversationSnapshot(compaction.summary, snapshot.entries[-keep:] if keep else ())

    def update_working_summary(self, summary) -> None:
        """Replace only the call working summary while retaining every raw tail entry."""
        self._snapshot = ConversationSnapshot(summary, self._snapshot.entries)

    def close(self) -> None:
        """清除可能包含逐轮转录或工作摘要的呼叫内存。"""
        self._snapshot = ConversationSnapshot()
        self._base_snapshot = ConversationSnapshot()


def _validate_compaction(snapshot: ConversationSnapshot, count: int, compaction: ConversationCompaction) -> int:
    covered = compaction.covered_entry_ids
    prefix = tuple(entry.entry_id for entry in snapshot.entries[: len(covered)])
    if snapshot.summary != compaction.previous_summary or prefix != covered:
        raise ValueError("压缩依据与当前对话上下文不匹配")
    keep = count - len(covered)
    if keep < 0:
        raise ValueError("被覆盖的对话数超过当前窗口条数")
    return keep
