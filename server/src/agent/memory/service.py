"""记忆写入、检索、选择和画像维护的统一入口。"""

import asyncio
from collections.abc import Mapping
from datetime import timezone

from src.infrastructure.config.public_aliases import PublicTermAlias
from src.infrastructure.models.rerank import RerankModule
from src.infrastructure.persistence.database.services.user_store import UserStore
from src.infrastructure.persistence.memory.errors import AcceptanceConflict, IndexConfigurationConflict
from src.infrastructure.persistence.memory.store import MemoryStore
from src.utils.logger import get_logger

from ._aliases import PublicAliases
from ._input import identifier, validate
from ._prepare import prepare, song_record
from ._presentation import MemorySearchConfig
from ._profile import UserProfileUpdater, validate_profile_history
from ._query import validate_query
from ._retrieval import locate_citywalk, retrieve
from ._selection import select, validate_selection
from .contracts import (
    DynamicPermissionReader,
    MemoryAccess,
    MemoryBudget,
    MemoryCandidates,
    MemoryConflictError,
    MemoryIndexNotReadyError,
    MemoryInput,
    MemoryNodeRef,
    MemoryQuery,
    MemorySelectionContext,
    MemorySourceRef,
    MemoryWriteResult,
    ProfileCommitResult,
    ProfileHistory,
    ProfileProposal,
    SelectedMemories,
    UserProfileSnapshot,
)

logger = get_logger(__name__)


class Memory:
    """记忆业务入口，使用 MemoryStore 和可选的重排模块。"""

    def __init__(
        self,
        *,
        store: MemoryStore | None = None,
        character_ids: frozenset[str],
        search_config: MemorySearchConfig | None = None,
        reranker: RerankModule | None = None,
        public_aliases: tuple[PublicTermAlias, ...] = (),
        profile_store: UserStore | None = None,
        dynamic_permissions: DynamicPermissionReader | None = None,
        profile_updaters: Mapping[str, UserProfileUpdater] | None = None,
    ) -> None:
        """注入统一存储入口和已配置角色；不创建连接、索引或数据库表。"""
        if not isinstance(character_ids, frozenset) or not character_ids:
            raise ValueError("character_ids must contain configured characters")
        for character_id in character_ids:
            identifier(character_id, "character_id")
        self._search_config = search_config
        self._reranker = reranker
        self._aliases = PublicAliases(public_aliases)
        self._record_store = store
        self._character_ids = character_ids
        self._profile_store = profile_store
        self._dynamic_permissions = dynamic_permissions
        self._profile_updaters = dict(profile_updaters or {})

    @property
    def _store(self) -> MemoryStore:
        if self._record_store is None:
            raise RuntimeError("未配置记忆正本和索引")
        return self._record_store

    def _profile_user(self, access: MemoryAccess) -> str:
        if not isinstance(access, MemoryAccess):
            raise TypeError("profile access requires MemoryAccess")
        identifier(access.character_id, "character_id")
        if access.user_id is None:
            raise ValueError("profile access requires user_id")
        identifier(access.user_id, "user_id")
        if access.character_id not in self._character_ids:
            raise PermissionError("unknown character")
        return access.user_id

    async def get_user_profile(self, access: MemoryAccess) -> UserProfileSnapshot:
        user_id = self._profile_user(access)
        if self._profile_store is None:
            raise RuntimeError("未配置用户画像存储")
        description = await asyncio.to_thread(self._profile_store.read_profile_description, user_id)
        return UserProfileSnapshot(user_id, description)

    async def propose_user_profile(
        self, access: MemoryAccess, history: ProfileHistory, current_profile: UserProfileSnapshot
    ) -> ProfileProposal | None:
        user_id = self._profile_user(access)
        if not isinstance(current_profile, UserProfileSnapshot):
            raise TypeError("current_profile must be UserProfileSnapshot")
        if current_profile.user_id != user_id:
            raise PermissionError("mismatched profile user")
        if not isinstance(current_profile.description, str):
            raise TypeError("profile description must be a string")
        validate_profile_history(history)
        updater = self._profile_updaters.get(access.character_id)
        if updater is None:
            raise RuntimeError("当前角色未配置画像生成模型")
        description = await updater.update_profile(history, current_profile.description)
        return ProfileProposal(user_id, description) if description else None

    async def commit_user_profile(self, access: MemoryAccess, proposal: ProfileProposal) -> ProfileCommitResult:
        user_id = self._profile_user(access)
        if not isinstance(proposal, ProfileProposal):
            raise TypeError("proposal must be ProfileProposal")
        if proposal.user_id != user_id:
            raise PermissionError("mismatched profile user")
        identifier(proposal.description, "description")
        if self._profile_store is None:
            raise RuntimeError("未配置用户画像存储")
        status, description = await asyncio.to_thread(
            self._profile_store.replace_profile_description, user_id, proposal.description.strip()
        )
        return ProfileCommitResult(status, UserProfileSnapshot(user_id, description))

    async def write(self, access: MemoryAccess, memory_input: MemoryInput) -> MemoryWriteResult:
        """校验访问及输入、组织内容和切片，再委托 Store 完成整个写入。

        调用方保证轮次结束及正式材料完整性。成功返回表示 Store 已完成索引；
        接纳冲突和配置错误转为公开错误，其他存储／模型错误保持原异常传播。
        """
        try:
            validate(access, memory_input, self._character_ids)
            if memory_input.kind == "song":
                when = memory_input.occurred_at
                occurred_at = when.astimezone(timezone.utc).isoformat() if when is not None else None
                result = await self._store.write_song(
                    song_record(memory_input.materials[0]),
                    memory_input.owner_character_id,
                    occurred_at,
                )
            else:
                result = await self._store.write(prepare(memory_input, self._store.chunker_version))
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

    async def resume_dynamic_ancestor(self, access: MemoryAccess, source_ref: MemorySourceRef) -> bool:
        """调用方确认正式来源仍可访问后，复用已接纳的祖先及其冻结索引。"""
        if access.character_id not in self._character_ids:
            raise PermissionError("unknown character")
        if source_ref.namespace not in ("dynamic_post", "dynamic_comment"):
            raise ValueError("dynamic ancestor requires a dynamic source")
        identifier(source_ref.record_id, "record_id")
        return await self._store.resume_dynamic_source(access.character_id, source_ref.namespace, source_ref.record_id)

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
            return await retrieve(
                self._store,
                access,
                query,
                max_candidates,
                association,
                self._search_config,
                self._aliases.expand(query.text),
                self._dynamic_permissions,
            )
        except IndexConfigurationConflict as exc:
            raise MemoryIndexNotReadyError(str(exc)) from exc
        except Exception as exc:
            logger.error("memory search failed error=%s", type(exc).__name__)
            raise

    async def locate_citywalk(self, access: MemoryAccess, query: MemoryQuery, clue: str) -> tuple[MemoryNodeRef, ...]:
        """定位授权的活动引用，完整正文仍由 search 读取。"""
        validate_query(access, query, self._character_ids, 1, 1, "context")
        if query.kinds != ("citywalk",):
            raise ValueError("citywalk location requires citywalk scope")
        return await locate_citywalk(self._store, access, query, clue)

    async def select(
        self,
        access: MemoryAccess,
        candidates: tuple[MemoryCandidates, ...],
        context: MemorySelectionContext,
        budget: MemoryBudget,
    ) -> SelectedMemories:
        """复核候选的权限和存在性，去重、重排并按整单元分配预算。"""
        try:
            validate_selection(access, candidates, context, budget, self._character_ids)
            return await select(
                self._store,
                self._reranker,
                self._search_config,
                access,
                candidates,
                context,
                budget,
                self._dynamic_permissions,
            )
        except Exception as exc:
            logger.error("memory select failed error=%s", type(exc).__name__)
            raise
