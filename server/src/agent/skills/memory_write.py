"""按受信身份提取、冻结并提交长期记忆。"""

from __future__ import annotations

import asyncio
import json
from dataclasses import dataclass, replace
from datetime import datetime
from enum import Enum
from uuid import NAMESPACE_URL, uuid5

from src.agent.memory import Memory
from src.agent.memory.contracts import (
    DynamicReplyInput,
    MemoryAccess,
    MemoryInput,
    MemorySourceRef,
    SongMemoryMaterial,
    TextMemoryMaterial,
)
from src.agent.memory.contracts import (
    MemoryWriteResult as RoundMemoryWriteResult,
)
from src.agent.skills.adapters.memory.writer import MemoryWriter
from src.agent.skills.contracts import SkillInvocation
from src.domain.agent import CancellationToken, SongKnowledgeDiscovered
from src.domain.dynamic_access import DynamicSourceUnavailable
from src.domain.memory_record import MemoryRecord, MemoryType, MemoryVisibility
from src.infrastructure.persistence.chat_rounds import FrozenRoundWrite
from src.infrastructure.persistence.database.vector_store import Document
from src.infrastructure.persistence.memory_events import MemoryEventStore
from src.utils.logger import get_logger
from src.utils.owned_operation import complete_owned


class MemoryScope(str, Enum):
    USER = "user"
    CHARACTER = "character"


class MemoryBasis(str, Enum):
    CONFIRMED_FACT = "confirmed_fact"
    USER_REQUEST = "user_request"


class MemoryWriteStatus(str, Enum):
    CREATED = "created"
    DUPLICATE = "duplicate"
    NO_CANDIDATE = "no_candidate"


@dataclass(frozen=True)
class MemoryEvent:
    source: str
    source_id: str
    occurred_at: datetime
    body: str
    scope: MemoryScope
    background: str = ""


@dataclass(frozen=True)
class MemoryFact:
    source: str
    source_id: str
    occurred_at: datetime
    content: str
    scope: MemoryScope
    basis: MemoryBasis


@dataclass(frozen=True)
class MemoryWriteResult:
    status: MemoryWriteStatus
    memory_ids: tuple[str, ...]
    source_id: str
    retrieval_enabled: bool = True


class MemoryWriteSkill:
    """模型只提取事件；事实直接提交，正本与索引失败均向上抛出。"""

    def __init__(
        self,
        config: dict,
        *,
        llm_service,
        memory_store,
        vector_store,
        characters,
        memory: Memory | None = None,
        dynamic_store=None,
    ) -> None:
        self._store = memory_store
        self._vectors = vector_store
        self._memory = memory
        self._dynamics = dynamic_store
        self._events = MemoryEventStore(memory_store.sql_session_factory)
        self._extractors = {
            key: MemoryWriter(
                config, llm_service.register_llm_module(f"skill.memory_write.extract.{key}", config["llm_module"])
            )
            for key in characters
        }

    async def write_dynamic(self, invocation: SkillInvocation, kind: str, target_id: str) -> None:
        """从业务库接纳正式原文、补齐授权父链并结算目标的索引状态。"""
        await complete_owned(self._write_dynamic(invocation, kind, target_id))

    async def _write_dynamic(self, invocation: SkillInvocation, kind: str, target_id: str) -> None:
        if self._memory is None or self._dynamics is None:
            raise RuntimeError("未配置正式动态记忆写入")
        chain = await asyncio.to_thread(
            self._dynamics.read_memory_chain, invocation.user_id, invocation.character_id, kind, target_id
        )
        post_ref = MemorySourceRef("dynamic_post", chain[0]["id"])
        access = MemoryAccess(invocation.character_id, invocation.user_id)
        for row in chain[:-1]:
            source = MemorySourceRef("dynamic_post" if row["kind"] == "post" else "dynamic_comment", row["id"])
            if not await self._memory.resume_dynamic_ancestor(access, source):
                await self._memory.write(access, _dynamic_input(access.character_id, post_ref, row))
        await self._memory.write(access, _dynamic_input(access.character_id, post_ref, chain[-1]))
        mark = (
            self._dynamics.update_dynamic_post_memory_state
            if kind == "post"
            else self._dynamics.update_dynamic_comment_memory_state
        )
        if not await asyncio.to_thread(mark, target_id, status="written"):
            raise RuntimeError(f"动态记忆状态更新失败 {kind}/{target_id}")

    async def index_published_dynamic(self, invocation: SkillInvocation, kind: str, target_id: str) -> None:
        status = await asyncio.to_thread(self._dynamics.read_memory_status, kind, target_id)
        if status == "pending":
            await self.write_dynamic(invocation, kind, target_id)

    async def recover_dynamic_writes(self, character_id: str) -> None:
        pending = await asyncio.to_thread(self._dynamics.pending_character_memory, character_id)
        for kind, target_id, user_id in pending:
            invocation = SkillInvocation(character_id, user_id, target_id, CancellationToken())
            try:
                await self.write_dynamic(invocation, kind, target_id)
            except DynamicSourceUnavailable as error:
                get_logger(__name__).info("跳过不可读的动态记忆 kind=%s id=%s reason=%s", kind, target_id, error)
                await asyncio.to_thread(self._dynamics.skip_unavailable_memory, kind, target_id, str(error))

    async def write_round(self, invocation: SkillInvocation, frozen: FrozenRoundWrite) -> RoundMemoryWriteResult:
        if self._memory is None:
            raise RuntimeError("未配置正式轮次记忆写入")
        access = MemoryAccess(invocation.character_id, invocation.require_user_id())
        materials = tuple(
            TextMemoryMaterial(
                MemorySourceRef("chat_message", message.message_id),
                message.speaker,
                message.speaker_id,
                message.text,
                message.occurred_at,
                None,
            )
            for message in frozen.materials
        )
        return await self._memory.write(
            access,
            MemoryInput(
                kind=frozen.kind,
                source_ref=MemorySourceRef("chat_round", frozen.round_id) if frozen.kind == "chat_round" else None,
                owner_character_id=frozen.character_id,
                subject_user_id=frozen.user_id,
                visibility="user_character_private",
                occurred_at=frozen.occurred_at,
                materials=materials,
                event_id=None,
                dynamic_link=None,
            ),
        )

    async def write_citywalk(
        self,
        invocation: SkillInvocation,
        *,
        event_id: str,
        report_id: str,
        occurred_at: datetime,
        materials: tuple[TextMemoryMaterial, ...],
    ) -> RoundMemoryWriteResult:
        if self._memory is None:
            raise RuntimeError("未配置城市漫步记忆写入")
        return await self._memory.write(
            MemoryAccess(invocation.character_id, invocation.user_id),
            MemoryInput(
                kind="citywalk",
                source_ref=MemorySourceRef("citywalk_report", report_id),
                owner_character_id=invocation.character_id,
                subject_user_id=None,
                visibility="character_private",
                occurred_at=occurred_at,
                materials=materials,
                event_id=event_id,
                dynamic_link=None,
            ),
        )

    async def write_song(
        self, invocation: SkillInvocation, stimulus: SongKnowledgeDiscovered
    ) -> RoundMemoryWriteResult:
        if self._memory is None:
            raise RuntimeError("未配置歌曲记忆写入")
        candidate = stimulus.candidate
        identity = json.dumps([stimulus.source_ref.source_id, stimulus.external_song_id.strip()], ensure_ascii=False)
        song_id = str(uuid5(NAMESPACE_URL, "song:" + identity))
        material = SongMemoryMaterial(
            song_id,
            candidate.song_name,
            (),
            candidate.introduction,
            candidate.lyrics,
            candidate.uploader,
            candidate.singers,
            candidate.lyric_keywords,
        )
        return await self._memory.write(
            MemoryAccess(invocation.character_id, invocation.user_id),
            MemoryInput("song", None, invocation.character_id, None, "public", None, (material,), None, None),
        )

    async def remember_event(self, invocation: SkillInvocation, *, event: MemoryEvent) -> MemoryWriteResult:
        """先冻结候选，再逐条提交；重试使用同一候选序列，不重新调用提取模型。"""
        identity = self._identity(invocation, event.source, event.source_id, event.scope)
        envelope = json.dumps(
            {"body": event.body, "background": event.background, "occurred_at": event.occurred_at.isoformat()},
            ensure_ascii=False,
            sort_keys=True,
        )
        frozen = await asyncio.to_thread(self._events.load, identity, envelope)
        if frozen is None:
            try:
                candidates = await self._extractors[invocation.character_id].extract_maintenance_candidates(
                    history=event.background, current_dialogue=event.body
                )
            except Exception:
                get_logger(__name__).exception("事件记忆提取失败 source=%s source_id=%s", event.source, event.source_id)
                raise
            proposed = [(candidate.memory_type.value, candidate.content) for candidate in candidates]
            subject = invocation.require_user_id() if event.scope is MemoryScope.USER else None
            frozen = await complete_owned(asyncio.to_thread(self._events.freeze, identity, envelope, proposed, subject))
        candidates, timestamp = frozen
        event = replace(event, occurred_at=datetime.fromisoformat(timestamp))
        return await self._commit(invocation, event, identity, candidates)

    async def commit_fact(self, invocation: SkillInvocation, *, fact: MemoryFact) -> MemoryWriteResult:
        """已确认事实与明确用户要求均不经过模型提取。"""
        if not isinstance(fact.basis, MemoryBasis):
            raise TypeError("记忆提交必须声明依据")
        if fact.basis is MemoryBasis.USER_REQUEST and fact.scope is not MemoryScope.USER:
            raise ValueError("用户明确要求只能写入该用户的私有记忆")
        identity = self._identity(invocation, fact.source, fact.source_id, fact.scope)
        if not fact.content.strip():
            raise ValueError("已确认记忆正文不能为空")
        if fact.source == "song_learned":
            return await self._commit_song_learned(invocation, fact, identity)
        kind = MemoryType.USER_FACT.value if fact.scope is MemoryScope.USER else MemoryType.AGENT_LIFE.value
        return await self._commit(invocation, fact, identity, [(kind, fact.content.strip())])

    async def _commit_song_learned(self, invocation, fact, identity) -> MemoryWriteResult:
        if self._memory is None:
            raise RuntimeError("未配置学会歌曲事实写入")
        if fact.scope is not MemoryScope.CHARACTER or fact.basis is not MemoryBasis.CONFIRMED_FACT:
            raise ValueError("学会歌曲的经历必须是角色私有的已确认事实")
        source = MemorySourceRef("accepted_fact", identity)
        material = TextMemoryMaterial(source, None, None, fact.content.strip(), fact.occurred_at, None)
        result = await self._memory.write(
            MemoryAccess(invocation.character_id, invocation.user_id),
            MemoryInput(
                "accepted_fact",
                source,
                invocation.character_id,
                None,
                "character_private",
                fact.occurred_at,
                (material,),
                None,
                None,
            ),
        )
        status = MemoryWriteStatus.CREATED if result.status == "created" else MemoryWriteStatus.DUPLICATE
        return MemoryWriteResult(status, result.memory_ids, fact.source_id)

    def _identity(self, invocation, source, source_id, scope) -> str:
        if invocation.character_id not in self._extractors:
            raise KeyError(invocation.character_id)
        if not source.strip() or not source_id.strip():
            raise ValueError("记忆来源类型和稳定来源标识不能为空")
        if not isinstance(scope, MemoryScope):
            raise TypeError("记忆作用域必须显式声明")
        subject = invocation.require_user_id() if scope is MemoryScope.USER else None
        return str(
            uuid5(NAMESPACE_URL, json.dumps(["memory-event", invocation.character_id, subject, source, source_id]))
        )

    async def _commit(self, invocation, value, identity, candidates) -> MemoryWriteResult:
        identifiers = []
        created = False
        retrieval_enabled = self._vectors.enabled
        for index, (kind, content) in enumerate(candidates):
            record_id = str(uuid5(NAMESPACE_URL, f"memory:{identity}:{index}"))
            vector_id = str(uuid5(NAMESPACE_URL, f"memory-vector:{identity}:{index}"))
            subject = invocation.require_user_id() if value.scope is MemoryScope.USER else None
            record = MemoryRecord(
                id=record_id,
                owner_character_id=invocation.character_id,
                subject_user_id=subject,
                memory_type=MemoryType(kind) if subject else MemoryType.AGENT_LIFE,
                visibility=MemoryVisibility.PRIVATE if subject else MemoryVisibility.CHARACTER_PRIVATE,
                source=value.source,
                content=content,
                happened_at=value.occurred_at,
                metadata={"source_id": value.source_id, "candidate_index": index, "memory_scope": value.scope.value},
            )
            try:
                new = await complete_owned(asyncio.to_thread(self._store.write_agent_memory_record_if_absent, record))
                if not retrieval_enabled:
                    identifiers.append(record_id)
                    created = created or new
                    continue
                document = Document(
                    content,
                    {
                        "user_id": subject or "",
                        "owner_character_id": invocation.character_id,
                        "memory_scope": value.scope.value,
                        "source_id": value.source_id,
                    },
                    id=vector_id,
                )
                ids = await complete_owned(asyncio.to_thread(self._vectors.upsert_documents, [document], [vector_id]))
                if ids != [vector_id]:
                    raise RuntimeError("记忆索引未确认预期向量标识")
                await complete_owned(
                    asyncio.to_thread(
                        self._store.link_agent_memory_embeddings,
                        record_id,
                        chunk_texts=[content],
                        embedding_ids=[vector_id],
                    )
                )
            except Exception:
                get_logger(__name__).exception("记忆提交未完成 source_id=%s candidate=%s", value.source_id, index)
                raise
            identifiers.append(record_id)
            created = created or new
        status = MemoryWriteStatus.CREATED if created else MemoryWriteStatus.DUPLICATE
        if not candidates:
            status = MemoryWriteStatus.NO_CANDIDATE
        return MemoryWriteResult(status, tuple(identifiers), value.source_id, retrieval_enabled)


def _dynamic_input(character_id, post_ref, row):
    kind = "dynamic_post" if row["kind"] == "post" else "dynamic_comment"
    author = {"user": "user", "agent": "character"}[row["author_type"]]
    ref = MemorySourceRef(kind, row["id"])
    when = row["occurred_at"]
    if kind == "dynamic_comment":
        parent = row["parent_comment_id"]
        link = DynamicReplyInput(
            post_ref, MemorySourceRef("dynamic_comment", parent) if parent is not None else post_ref
        )
        visibility = "user_character_private"
    else:
        link = None
        visibility = {
            "global": "public",
            "private": ("user_private" if author == "user" else "user_character_private"),
        }[row["visibility"]]
    return MemoryInput(
        kind=kind,
        source_ref=None,
        owner_character_id=character_id,
        subject_user_id=None if visibility == "public" else row["owner_user_id"],
        visibility=visibility,
        occurred_at=when,
        materials=(TextMemoryMaterial(ref, author, row["author_id"], row["content"], when, None),),
        event_id=None,
        dynamic_link=link,
    )
