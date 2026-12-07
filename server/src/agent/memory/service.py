"""Memory 写入入口；调用方负责已结束轮次和正式材料完整性。"""

from src.infrastructure.persistence.memory.errors import AcceptanceConflict, IndexConfigurationConflict
from src.infrastructure.persistence.memory.store import MemoryStore
from src.utils.logger import get_logger

from ._input import identifier, validate
from ._prepare import prepare
from ._presentation import MemorySearchConfig
from ._query import validate_query
from ._retrieval import retrieve
from .contracts import (
    MemoryAccess,
    MemoryCandidates,
    MemoryConflictError,
    MemoryIndexNotReadyError,
    MemoryInput,
    MemoryNodeRef,
    MemoryQuery,
    MemoryWriteResult,
)

logger = get_logger(__name__)


class Memory:
    """记忆业务入口；唯一存储依赖为 MemoryStore，不持有模型或数据库客户端。"""

    def __init__(
        self, *, store: MemoryStore, character_ids: frozenset[str], search_config: MemorySearchConfig | None = None
    ) -> None:
        """注入统一存储入口和已配置角色；不创建连接、索引或数据库表。"""
        if not isinstance(character_ids, frozenset) or not character_ids:
            raise ValueError("character_ids must contain configured characters")
        for character_id in character_ids:
            identifier(character_id, "character_id")
        self._search_config = search_config
        self._store = store
        self._character_ids = character_ids

    async def write(self, access: MemoryAccess, memory_input: MemoryInput) -> MemoryWriteResult:
        """校验访问及输入、组织内容和切片，再委托 Store 完成整个写入。

        调用方保证轮次结束及正式材料完整性。成功返回表示 Store 已完成索引；
        接纳冲突和配置错误转为公开错误，其他存储／模型错误保持原异常传播。
        """
        try:
            validate(access, memory_input, self._character_ids)
            result = await self._store.write(prepare(memory_input))
            return MemoryWriteResult(
                object_ref=MemoryNodeRef("object", result.object_id),
                memory_ids=result.content_ids,
                status="created" if result.created else "unchanged",
            )
        except AcceptanceConflict as exc:
            raise MemoryConflictError(str(exc)) from exc
        except IndexConfigurationConflict as exc:
            raise MemoryIndexNotReadyError(str(exc)) from exc
        except Exception as exc:
            logger.error("memory write failed: %s", type(exc).__name__)
            raise

    async def search(
        self,
        access: MemoryAccess,
        query: MemoryQuery,
        *,
        max_candidates: int | None = None,
        association: str = "context",
    ) -> MemoryCandidates:
        """双路召回并可选补同轮；不去重、不重排、不回显请求或内部片段。"""
        if self._search_config is None:
            raise RuntimeError("search requires capacities and the reply token counter")
        try:
            validate_query(
                access,
                query,
                self._character_ids,
                max_candidates,
                self._search_config.max_candidates_limit,
                association,
            )
            return await retrieve(self._store, access, query, max_candidates, association, self._search_config)
        except IndexConfigurationConflict as exc:
            raise MemoryIndexNotReadyError(str(exc)) from exc
        except Exception as exc:
            logger.error("memory search failed error=%s", type(exc).__name__)
            raise
