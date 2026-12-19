"""按受信身份提取、冻结并提交长期记忆。"""

from __future__ import annotations

import asyncio
import json
from dataclasses import dataclass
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
from src.agent.skills.contracts import SkillInvocation
from src.domain.agent import CancellationToken, SongKnowledgeDiscovered
from src.domain.dynamic_access import DynamicSourceUnavailable
from src.domain.model_call import ModelCall
from src.infrastructure.persistence.chat_rounds import FrozenRoundWrite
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


class MemoryWriteSkill:
    """将业务正本材料交给统一记忆模块。"""

    def __init__(self, *, memory: Memory, dynamic_store=None) -> None:
        self._memory = memory
        self._dynamics = dynamic_store

    async def write_dynamic(self, invocation: SkillInvocation, kind: str, target_id: str) -> None:
        """从业务库接纳正式原文、补齐授权父链并结算目标的索引状态。"""
        await complete_owned(self._write_dynamic(invocation, kind, target_id))

    async def _write_dynamic(self, invocation: SkillInvocation, kind: str, target_id: str) -> None:
        if self._dynamics is None:
            raise RuntimeError("未配置正式动态记忆写入")
        chain = await asyncio.to_thread(
            self._dynamics.read_memory_chain, invocation.user_id, invocation.character_id, kind, target_id
        )
        post_ref = MemorySourceRef("dynamic_post", chain[0]["id"])
        access = MemoryAccess(invocation.character_id, invocation.user_id)
        for row in chain:
            await self._memory.write(access, _dynamic_input(access.character_id, post_ref, row))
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
            invocation = SkillInvocation(character_id, ModelCall.task(user_id), target_id, CancellationToken())
            try:
                await self.write_dynamic(invocation, kind, target_id)
            except DynamicSourceUnavailable as error:
                get_logger(__name__).info("跳过不可读的动态记忆 kind=%s id=%s reason=%s", kind, target_id, error)
                await asyncio.to_thread(self._dynamics.skip_unavailable_memory, kind, target_id, str(error))

    async def write_round(self, invocation: SkillInvocation, frozen: FrozenRoundWrite) -> RoundMemoryWriteResult:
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

    async def commit_fact(self, invocation: SkillInvocation, *, fact: MemoryFact) -> MemoryWriteResult:
        """已确认事实与明确用户要求均不经过模型提取。"""
        if fact.scope is not MemoryScope.CHARACTER or fact.basis is not MemoryBasis.CONFIRMED_FACT:
            raise ValueError("学会歌曲的经历必须是角色私有的已确认事实")
        if fact.source != "song_learned" or not fact.source_id.strip() or not fact.content.strip():
            raise ValueError("学歌事实须包含有效的来源、标识及正文")
        key = ["memory-event", invocation.character_id, None, fact.source, fact.source_id]
        identity = str(uuid5(NAMESPACE_URL, json.dumps(key)))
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
