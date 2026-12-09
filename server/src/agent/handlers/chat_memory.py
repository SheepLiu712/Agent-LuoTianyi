"""聊天和主动发言的候选交接、轮次结算及待写入恢复。"""

import asyncio
import re
from contextlib import asynccontextmanager
from dataclasses import dataclass, field, replace
from datetime import date, datetime, timedelta
from typing import Literal
from weakref import WeakKeyDictionary, WeakValueDictionary
from zoneinfo import ZoneInfo

from src.agent.context import InteractionContext
from src.agent.context.models import ConversationEntry, ConversationSnapshot, UserContextSnapshot
from src.agent.memory.contracts import (
    MemoryBudget,
    MemoryCandidates,
    MemoryQuery,
    MemorySelectionContext,
    MemorySourceRef,
    TextMemoryMaterial,
)
from src.agent.skills.contracts import SkillInvocation
from src.agent.skills.memory_retrieval import MemoryRetrievalSkill
from src.agent.skills.memory_write import MemoryWriteSkill
from src.domain.agent import CancellationReason, CancellationToken, PreprocessedInput
from src.domain.agent.interaction_snapshot import ChatInteractionSnapshot
from src.infrastructure.persistence.chat_rounds import (
    ChatRoundStore,
    FinalStatus,
    FormalRoundMessage,
    FrozenRoundWrite,
    RoundKind,
)
from src.utils.enum_type import ConversationSource
from src.utils.owned_operation import complete_owned

_RELATIVE_DAYS = {"今天": 0, "昨天": 1, "前天": 2}
_DATE_PATTERN = re.compile(
    r"(?<![大前明])(?:今天|昨天|前天)|(?<![0-9])(?P<year>[0-9]{4})[-/.](?P<month>[0-9]{1,2})[-/.]"
    r"(?P<day>[0-9]{1,2})(?![0-9])|(?:(?P<cn_year>[0-9]{4})年)?"
    r"(?P<cn_month>[0-9]{1,2})月(?P<cn_day>[0-9]{1,2})[日号]"
)
_FULL_EXPERIENCE = re.compile(r"完整|全部|所有|整个|从头到尾|全程|详细讲讲")
_CITYWALK_NOUN = re.compile(r"漫步|散步|逛街")
_WALK_REFERENCE = re.compile(r"漫步|散步|逛街|见闻|经历|行程|过程|那次|这次|那一趟|这一趟")

_WALK_DETAIL = re.compile(r"(?:买了什么|买了啥|看到了什么|见到了什么|吃了什么|喝了什么)[？?。！!\s]*$")
_PLACE_QUERY_FRAME = re.compile(
    r"从头到尾|详细讲讲|能不能|可以|告诉我|回顾一下|说一下|讲一下|"
    r"讲讲|说说|那一次|这一次|那次|这次|那一趟|这一趟|刚才|"
    r"城市漫步|漫步|散步|逛街|完整|全部|所有|整个|全程|经历|过程|见闻|行程|"
    r"请|[，。？！、,.?!：:\s]"
)
_PLACE_SUFFIX = re.compile(r"(?:店|馆|公园|广场|商场|市场|剧院|寺|桥|路|街|巷)$")
_CITYWALK_NOT_FOUND = "没有找到符合所提地点或日期的城市漫步，请向用户确认地点或日期。"
_CITYWALK_AMBIGUOUS = "找到多次符合条件的城市漫步，请询问用户具体地点或日期以区分活动。"


def full_experience_requested(text: str) -> bool:
    return bool(_FULL_EXPERIENCE.search(text) and _WALK_REFERENCE.search(text))


def citywalk_place_clue(text: str) -> str:
    text = _DATE_PATTERN.sub("", _WALK_DETAIL.sub("", text))
    return _PLACE_QUERY_FRAME.sub("", text).strip("的在到去于吗呢吧")


def names_citywalk_or_place(text: str, clue: str) -> bool:
    return bool(_CITYWALK_NOUN.search(text) or _PLACE_SUFFIX.search(clue))


def explicit_date(text: str, now: datetime, timezone: ZoneInfo) -> date | None:
    """只解释当前消息中无歧义的单日表达。"""
    today = now.astimezone(timezone).date()
    days = set()
    for match in _DATE_PATTERN.finditer(text):
        relative = _RELATIVE_DAYS.get(match[0])
        if relative is not None:
            days.add(today - timedelta(days=relative))
            continue
        year = match["year"] or match["cn_year"] or today.year
        month, day = match["month"] or match["cn_month"], match["day"] or match["cn_day"]
        try:
            days.add(date(int(year), int(month), int(day)))
        except ValueError:
            return None
    return days.pop() if len(days) == 1 else None


def previous_user_text(snapshot: ConversationSnapshot, message_id: str) -> str:
    for i, item in enumerate(snapshot.entries):
        if item.entry_id == message_id:
            return next(
                (
                    entry.content.text
                    for entry in reversed(snapshot.entries[:i])
                    if entry.source == ConversationSource.USER.value
                ),
                "",
            )
    return ""


@dataclass(frozen=True)
class PreparedMemory:
    candidates: MemoryCandidates
    message: FormalRoundMessage


def chat_search_text(entry: ConversationEntry, snapshot: ConversationSnapshot) -> str:
    """原样保留当前输入，并补充至多四条、共四百字符的近期对话。"""
    pivot = next((i for i, item in enumerate(snapshot.entries) if item.entry_id == entry.entry_id), None)
    preceding = (
        snapshot.entries[:pivot]
        if pivot is not None
        else (item for item in snapshot.entries if item.timestamp < entry.timestamp)
    )
    recent = [
        item.content.text.strip()[-400:]
        for item in preceding
        if item.source in (ConversationSource.USER.value, ConversationSource.AGENT.value)
    ]
    context = "\n".join(recent[-4:])[-400:].strip()
    return "\n".join(part for part in (entry.content.text, context) if part)


class PreprocessedMemoryBuffer:
    """候选按交互隔离，以刺激标识保存；未消费输入可随下一批一起回复。"""

    def __init__(self) -> None:
        self._entries: WeakKeyDictionary[InteractionContext, dict[str, PreparedMemory]] = WeakKeyDictionary()

    def put(self, context: InteractionContext, stimulus_id: str, prepared: PreparedMemory) -> None:
        self._entries.setdefault(context, {})[stimulus_id] = prepared

    def collect(self, context: InteractionContext, inputs: tuple[PreprocessedInput, ...]) -> tuple[PreparedMemory, ...]:
        entries = self._entries.get(context, {})
        return tuple(entries[item.stimulus_id] for item in inputs if item.conversation_entry_ids)

    def discard(self, context: InteractionContext, inputs: tuple[PreprocessedInput, ...]) -> None:
        entries = self._entries.get(context, {})
        for item in inputs:
            entries.pop(item.stimulus_id, None)


def round_message(
    entry: ConversationEntry, speaker: Literal["user", "character"], speaker_id: str
) -> FormalRoundMessage:
    # 聊天历史使用服务器本地时间，冻结材料保留对应的带时区时间。
    return FormalRoundMessage(entry.entry_id, speaker, speaker_id, entry.content.text, entry.timestamp.astimezone())


def _selection_context(
    invocation: SkillInvocation, topic: str, snapshot: ConversationSnapshot, user: UserContextSnapshot
) -> MemorySelectionContext:
    speakers = {
        ConversationSource.USER.value: ("user", invocation.require_user_id()),
        ConversationSource.AGENT.value: ("character", invocation.character_id),
    }
    recent = tuple(
        TextMemoryMaterial(
            MemorySourceRef("chat_message", entry.entry_id),
            speakers[entry.source][0],
            speakers[entry.source][1],
            entry.content.text,
            entry.timestamp.astimezone(),
            None,
        )
        for entry in snapshot.entries
        if entry.source in speakers and entry.content.text.strip()
    )
    return MemorySelectionContext(topic, recent, tuple(entry.source_ref for entry in recent), user.profile.description)


@dataclass(frozen=True)
class ChatMemoryPipeline:
    retrieval: MemoryRetrievalSkill
    writer: MemoryWriteSkill
    rounds: ChatRoundStore
    max_candidates: int
    budget: MemoryBudget
    _index_locks: WeakValueDictionary[tuple[str, str], asyncio.Lock] = field(
        default_factory=WeakValueDictionary, init=False, repr=False, compare=False
    )

    def __post_init__(self) -> None:
        for value in (self.budget.max_items, self.budget.max_tokens):
            if type(value) is not int or value <= 0:
                raise ValueError("聊天记忆整理预算必须为正整数")

    async def search(
        self,
        invocation: SkillInvocation,
        text: str,
        interaction: ChatInteractionSnapshot,
        current_text: str | None = None,
    ) -> MemoryCandidates:
        if current_text and full_experience_requested(current_text):
            if names_citywalk_or_place(current_text, citywalk_place_clue(current_text)):
                return MemoryCandidates(())
        day = explicit_date(current_text, interaction.now, interaction.timezone) if current_text is not None else None
        query = MemoryQuery(
            text,
            interaction.now,
            interaction.timezone.key,
            ("public", "character", "user"),
            date_from=day,
            date_to=day,
        )
        async with self._index_lock(invocation):
            if day is not None and current_text and _WALK_DETAIL.search(current_text):
                clue = citywalk_place_clue(current_text)
                if clue:
                    scoped = replace(query, text=current_text, scopes=("character",), kinds=("citywalk",))
                    refs = await self.retrieval.locate_citywalk(invocation, scoped, clue)
                    if len(refs) == 1:
                        query = replace(scoped, text=query.text, object_ref=refs[0])
            return await self.retrieval.search_memory(
                invocation, query=query, max_candidates=self.max_candidates, association="context"
            )

    def _index_lock(self, invocation: SkillInvocation) -> asyncio.Lock:
        key = (invocation.character_id, invocation.require_user_id())
        return self._index_locks.setdefault(key, asyncio.Lock())

    async def select_chat(
        self,
        invocation: SkillInvocation,
        prepared: tuple[PreparedMemory, ...],
        topic: str,
        snapshot: ConversationSnapshot,
        user: UserContextSnapshot,
        interaction: ChatInteractionSnapshot,
    ) -> list[str]:
        candidates = tuple(item.candidates for item in prepared)
        message = next(
            (item.message for item in reversed(prepared) if full_experience_requested(item.message.text)),
            None,
        )
        if message is not None:
            complete = await self._complete_citywalk(invocation, message, snapshot, interaction)
            if isinstance(complete, str):
                return [complete]
            if complete is not None:
                candidates = (complete,)
        return await self.select(invocation, candidates, topic, snapshot, user)

    async def _complete_citywalk(
        self,
        invocation: SkillInvocation,
        message: FormalRoundMessage,
        snapshot: ConversationSnapshot,
        interaction: ChatInteractionSnapshot,
    ) -> MemoryCandidates | str | None:
        day = explicit_date(message.text, interaction.now, interaction.timezone)
        locate = MemoryQuery(
            message.text,
            interaction.now,
            interaction.timezone.key,
            ("character",),
            ("citywalk",),
            date_from=day,
            date_to=day,
        )
        prior = (
            previous_user_text(snapshot, message.message_id)
            if re.search(r"[这那](?:次|一趟)|刚才", message.text)
            else ""
        )
        clue = citywalk_place_clue(message.text)
        prior_clue = citywalk_place_clue(prior) if not clue else ""
        explicit_walk = names_citywalk_or_place(message.text + prior, clue or prior_clue)
        if not (clue or prior_clue or explicit_walk):
            return None
        async with self._index_lock(invocation):
            refs = await self.retrieval.locate_citywalk(invocation, locate, clue or prior_clue)
            if not refs and prior_clue and explicit_walk:
                refs = await self.retrieval.locate_citywalk(invocation, locate, "")
            if not refs:
                return _CITYWALK_NOT_FOUND if explicit_walk else None
            if len(refs) > 1:
                return _CITYWALK_AMBIGUOUS
            query = replace(locate, text="", object_ref=refs[0], date_from=None, date_to=None)
            return await self.retrieval.search_memory(
                invocation, query=query, max_candidates=None, association="complete_object"
            )

    async def select(
        self,
        invocation: SkillInvocation,
        candidates: tuple[MemoryCandidates, ...],
        topic: str,
        snapshot: ConversationSnapshot,
        user: UserContextSnapshot,
    ) -> list[str]:
        selected = await self.retrieval.select_memory(
            invocation, candidates, _selection_context(invocation, topic, snapshot, user), self.budget
        )
        return self.retrieval.render_selected(selected)

    async def unsettled_inputs(
        self, invocation: SkillInvocation, prepared: tuple[PreparedMemory, ...]
    ) -> tuple[PreparedMemory, ...]:
        settled = await asyncio.to_thread(
            self.rounds.settled_chat_rounds,
            character_id=invocation.character_id,
            user_id=invocation.require_user_id(),
            message_ids=tuple(item.message.message_id for item in prepared),
        )
        for frozen, pending in settled:
            if pending:
                await complete_owned(self._write(invocation, frozen))
        used = {message.message_id for frozen, _ in settled for message in frozen.materials}
        return tuple(item for item in prepared if item.message.message_id not in used)

    @asynccontextmanager
    async def round(
        self,
        invocation: SkillInvocation,
        round_id: str,
        *,
        kind: RoundKind,
        occurred_at: datetime,
        user_messages: tuple[FormalRoundMessage, ...] = (),
    ):
        status: FinalStatus | None = None

        async def open_round() -> None:
            nonlocal status
            await asyncio.to_thread(
                self.rounds.open_round,
                round_id=round_id,
                character_id=invocation.character_id,
                user_id=invocation.require_user_id(),
                kind=kind,
                user_messages=user_messages,
                occurred_at=occurred_at,
            )
            status = "interrupted"

        try:
            await complete_owned(open_round())
            yield round_id
            status = "completed"
        finally:
            if status is not None:
                await complete_owned(self._settle(invocation, round_id, status))

    async def _settle(self, invocation: SkillInvocation, round_id: str, status: FinalStatus) -> None:
        if invocation.cancellation.is_cancelled:
            status = "interrupted"
        if invocation.cancellation.reason is CancellationReason.SUPERSEDED:
            if await asyncio.to_thread(self.rounds.discard_unreplied, round_id=round_id):
                return
        frozen = await asyncio.to_thread(self.rounds.finalize_and_register_write, round_id=round_id, status=status)
        if frozen is not None:
            await self._write(invocation, frozen)

    async def _write(self, invocation: SkillInvocation, frozen: FrozenRoundWrite) -> None:
        # 正式回复已交付时，新输入可并行落库。召回等待同一用户的在途索引写入退出。
        async with self._index_lock(invocation):
            await self.writer.write_round(invocation, frozen)
            await asyncio.to_thread(self.rounds.mark_written, round_id=frozen.round_id)

    async def recover_pending_memory_writes(self, character_id: str) -> None:
        pending = await asyncio.to_thread(self.rounds.recover_pending_writes, character_id=character_id)
        for frozen in pending:
            invocation = SkillInvocation(frozen.character_id, frozen.user_id, frozen.round_id, CancellationToken())
            await complete_owned(self._write(invocation, frozen))
