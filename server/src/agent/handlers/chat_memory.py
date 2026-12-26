"""聊天和主动发言的候选交接、轮次结算及待写入恢复。"""

import asyncio
import re
from collections.abc import Iterator, Sequence
from contextlib import asynccontextmanager
from dataclasses import dataclass, field, replace
from datetime import date, datetime, timedelta, tzinfo
from typing import Literal
from weakref import WeakKeyDictionary, WeakValueDictionary

from src.agent.context import InteractionContext
from src.agent.context.models import ConversationEntry, ConversationSnapshot, UserContextSnapshot
from src.agent.memory.contracts import (
    MemoryBudget,
    MemoryCandidates,
    MemoryNodeRef,
    MemoryQuery,
    MemorySelectionContext,
    MemorySourceRef,
    SelectedMemories,
    TextMemoryMaterial,
)
from src.agent.skills.contracts import SkillInvocation
from src.agent.skills.memory_retrieval import MemoryRetrievalSkill
from src.agent.skills.memory_write import MemoryWriteSkill
from src.domain.agent import CancellationReason, CancellationToken, PreprocessedInput
from src.domain.agent.interaction_snapshot import ChatInteractionSnapshot
from src.domain.model_call import ModelCall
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
_CLAUSE_BOUNDARY = re.compile(r"[，,。；;！？!?：:\n]|(?<![0-9])\.|\.(?![0-9])")
_DATE_RANGE_PREFIXES = ("截至", "截止", "截止到")
_DATE_RANGE_SUFFIX = re.compile(r"\s*(?:之前|以前|前)")
_HISTORY_LEAD = re.compile(
    r"\s*(?:(?:凌晨|早上|上午|中午|下午|傍晚|晚上|夜里|之前|刚才|上次|的时候)\s*)?"
    r"(?:(?:我们|你们|咱们|大家|[我你她他])\s*)?(?:(?:一起|还|又|都)\s*)?"
    r"(?:[跟和同与对](?:我们|你们|咱们|大家|[我你她他])\s*)?(?:(?:一起|还|又|都)\s*)?"
)
_HISTORY_ACTION = re.compile(
    r"(?:聊|谈|说|讨论|提|提到)(?:过|了)|(?:回忆|回顾|复盘)(?:了|过|一下)?(?:什么|哪些)|记得(?:些?什么|哪些)"
    r"|(?:发生|去|到|做|见|遇到|参加|参观|看|看到|见到|买|吃|喝|逛|收到)(?:了|过)"
    r"|的?(?:聊天|对话|谈话)(?:内容|记录)|的?(?:城市漫步|漫步|散步|逛街)(?:经历|见闻)\s*$"
)
_HISTORY_QUESTION = re.compile(r"什么|啥|哪些|哪[天儿里次]|怎么样|如何|[吗呢?？][。！!\s]*$")
_RECALL_REQUEST = re.compile(r"\s*(?:帮我|请)?(?:回忆|回顾|复盘)")

_SENTENCE_END = re.compile(r"[\s。.!！?？…，,；;：:]+$")
_PARENTHESIZED_FACE = re.compile(r"[（(](?:[^\w（）()\n]|_)+(?:ω(?:[^\w（）()\n]|_)+)?[)）]")
_FOLLOWUP_SYMBOLS = re.compile(r"[~～\u2600-\u27BF\u200D\uFE0F\U0001F300-\U0001FAFF]+")
_FOLLOWUP_ASIDE = re.compile(r"我(?:就|来)?(?:负责听|听着|听你说|洗耳恭听)")
_PURE_CONTINUATION = re.compile(r"(?:那|那么)?(?:后来|然后|接着|接下来)(?:呢|怎么样了?)?")
_CONTEXT_FOLLOWUP = re.compile(
    r"(?:那|那就)?(?:你)?(?:来)?(?:起个头|开个头)(?:吧|呢|好吗)?"
    r"|(?:那就|就)(?:选|用|定)?(?:这个|那个|这样)(?:吧|好了)?"
    r"|(?:那天|那次|那件事|这件事|这个|那个|那个人|那边)"
    r"(?:呢|(?:后来)?(?:怎么样了?|怎么了|发生了什么|要带什么|还要准备什么|怎么办))"
)

_FULL_EXPERIENCE = re.compile(r"完整|全部|所有|整个|从头到尾|全程|详细讲讲")
_CITYWALK_NOUN = re.compile(r"漫步|散步|逛街")
_PAST_WALK = re.compile(r"的?(?:城市漫步|漫步|散步|逛街)\s*$")
_WALK_REFERENCE = re.compile(r"漫步|散步|逛街|见闻|经历|行程|过程|那次|这次|那一趟|这一趟")

_WALK_DETAIL = re.compile(r"(?:买了什么|买了啥|看到了什么|见到了什么|吃了什么|喝了什么)[？?。！!\s]*$")
_NON_LOCATION_PREFIX = re.compile(
    r"打算|计划|准备|还没|如果|明天|后天|聊聊|讨论|想知道|记得|(?:想要?|将要?|需要|要|得|会|可以)(?:去|到|在)"
)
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


def explicit_date(text: str, now: datetime, timezone: tzinfo) -> date | None:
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


def _clauses(text: str) -> Iterator[str]:
    start = 0
    for boundary in _CLAUSE_BOUNDARY.finditer(text):
        yield text[start : boundary.end()]
        start = boundary.end()
    yield text[start:]


def _recall_clauses(text: str) -> Iterator[tuple[str, str]]:
    clauses = tuple(_clauses(text))
    requests = tuple(_HISTORY_QUESTION.search(clause) or _RECALL_REQUEST.match(clause) for clause in clauses)
    has_request = any(requests)
    previous_comma_clause = ""
    for clause, request in zip(clauses, requests, strict=True):
        body = _SENTENCE_END.sub("", clause)
        if request or not has_request:
            yield previous_comma_clause, body
        previous_comma_clause = body.lstrip() if clause.endswith(("，", ",")) else ""


def _dated_clauses(text: str) -> Iterator[tuple[str, str, bool]]:
    """产出日期左右两侧的文本，以及该日期是否表达单日。"""
    for previous, clause in _recall_clauses(text):
        if _DATE_PATTERN.fullmatch(previous):
            clause = f"{previous} {clause}"
        location = previous if previous.startswith(("在", "于")) or _PLACE_SUFFIX.search(previous) else ""
        for match in _DATE_PATTERN.finditer(clause):
            before = clause[: match.start()].strip()
            after = clause[match.end() :]
            range_suffix = _DATE_RANGE_SUFFIX.match(after)
            if range_suffix:
                after = after[range_suffix.end() :]
            single_day = range_suffix is None and not before.endswith(_DATE_RANGE_PREFIXES)
            yield before or location, _HISTORY_LEAD.sub("", after, count=1), single_day


def _walk_detail_place(text: str, before_date: str = "") -> str:
    detail = _WALK_DETAIL.search(text)
    if detail is None:
        return ""
    place = text[: detail.start()].strip() or before_date
    return "" if _NON_LOCATION_PREFIX.search(place) else citywalk_place_clue(place)


def _looks_back(text: str) -> bool:
    return bool(_HISTORY_ACTION.match(text) or _walk_detail_place(text))


def history_filter_date(current_text: str, now: datetime, timezone: tzinfo) -> date | None:
    """当前消息中的单日表达直接限定回顾时，按本地发生日过滤。"""
    day = explicit_date(current_text, now, timezone)
    today = now.astimezone(timezone).date()
    if day is None or day > today:
        return None
    for _, tail, single_day in _dated_clauses(current_text):
        if single_day and (_looks_back(tail) or (day < today and _PAST_WALK.fullmatch(tail))):
            return day
    return None


def _is_history_question(text: str) -> bool:
    if not _HISTORY_QUESTION.search(text):
        return False
    return any(_looks_back(tail) for _, tail, _ in _dated_clauses(text)) or any(
        _looks_back(_HISTORY_LEAD.sub("", clause, count=1)) for _, clause in _recall_clauses(text)
    )


def _followup_phrase(text: str) -> str:
    text = _PARENTHESIZED_FACE.sub("", text)
    phrase = _SENTENCE_END.sub("", _FOLLOWUP_SYMBOLS.sub("", text).lstrip())
    if len(phrase) > 24:
        return ""
    clauses = filter(None, (clause.strip() for clause in _CLAUSE_BOUNDARY.split(phrase)))
    head = next(clauses, "")
    return head if all(map(_FOLLOWUP_ASIDE.fullmatch, clauses)) else ""


def build_chat_search_text(current_text: str, recent_texts: Sequence[tuple[Literal["user", "character"], str]]) -> str:
    """按需补入上文。上文按时间从早到晚排列，且均早于当前输入。"""
    phrase = _followup_phrase(current_text)
    continuation = _PURE_CONTINUATION.fullmatch(phrase)
    if not (continuation or _CONTEXT_FOLLOWUP.fullmatch(phrase)):
        return current_text
    previous_two = recent_texts[-2:]
    if (
        continuation
        and len(previous_two) == 2
        and all(speaker == "user" and _is_history_question(text) for speaker, text in previous_two)
    ):
        tails = (text.strip()[-120:] for _, text in previous_two)
        return "\n".join((current_text, *tails))
    for _, text in reversed(recent_texts):
        tail = text.strip()[-120:]
        if tail:
            return current_text + "\n" + tail
    return current_text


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
    """从快照中截取当前输入之前的对话，用于构造搜索文本。"""
    pivot = next((i for i, item in enumerate(snapshot.entries) if item.entry_id == entry.entry_id), None)
    preceding = (
        snapshot.entries[:pivot]
        if pivot is not None
        else (item for item in snapshot.entries if item.timestamp < entry.timestamp)
    )
    speakers: dict[str, Literal["user", "character"]] = {
        ConversationSource.USER.value: "user",
        ConversationSource.AGENT.value: "character",
    }
    recent = [(speakers[item.source], item.content.text) for item in preceding if item.source in speakers]
    return build_chat_search_text(entry.content.text, recent)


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


def allow_previous(text: str, now: datetime, timezone: tzinfo) -> bool:
    # 受限查询只使用本次检索结果，避免旧引用绕过日期和活动定位。
    if full_experience_requested(text) or history_filter_date(text, now, timezone) is not None:
        return False
    if any(_DATE_PATTERN.search(clause) and _HISTORY_QUESTION.search(clause) for clause in _clauses(text)):
        return False
    if names_citywalk_or_place(text, citywalk_place_clue(text)):
        return False
    place = _walk_detail_place(text)
    places = [place, *(_walk_detail_place(tail, before) for before, tail, _ in _dated_clauses(text))]
    return all(place in ("", "那里", "这里", "那儿", "这儿", "那边", "这边") for place in places)


def selected_refs(selected: SelectedMemories) -> tuple[MemoryNodeRef, ...]:
    # 截断的正文不能在下一轮凭引用扩展为完整原文。
    return tuple(
        dict.fromkeys(
            material.content_ref for unit in selected.items if not unit.source_truncated for material in unit.materials
        )
    )


def _recent_rounds(materials):
    """仅取最近两组用户消息及其回复。末尾尚未回复的输入由 topic 单独提供。"""
    end = len(materials)
    while end and materials[end - 1].speaker == "user":
        end -= 1
    start = end
    for _ in range(2):
        boundary = start
        while start and materials[start - 1].speaker == "character":
            start -= 1
        if not start:
            return materials[boundary:end]
        while start and materials[start - 1].speaker == "user":
            start -= 1
    return materials[start:end]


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
    return MemorySelectionContext(
        topic,
        _recent_rounds(recent),
        tuple(entry.source_ref for entry in recent),
        user.profile.description,
        complete_chat_rounds=True,
    )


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
        day = history_filter_date(current_text, interaction.now, interaction.timezone) if current_text else None
        query = MemoryQuery(
            text,
            interaction.now,
            interaction.timezone.key,
            ("public", "character", "user"),
            date_from=day,
            date_to=day,
        )
        async with self._index_lock(invocation):
            if day is not None and current_text:
                clue = next(
                    (
                        place
                        for before, tail, single_day in _dated_clauses(current_text)
                        if single_day and (place := _walk_detail_place(tail, before))
                    ),
                    "",
                )
                if clue:
                    scoped = replace(query, text=current_text, scopes=("character",), kinds=("citywalk",))
                    refs = await self.retrieval.locate_citywalk(invocation, scoped, clue)
                    if len(refs) == 1:
                        query = replace(scoped, text=query.text, object_ref=refs[0])
            return await self.retrieval.search_memory(
                invocation, query=query, max_candidates=self.max_candidates, association="reply"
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
        previous: tuple[MemoryNodeRef, ...],
    ) -> tuple[list[str], tuple[MemoryNodeRef, ...]]:
        candidates = tuple(item.candidates for item in prepared)
        message = next(
            (item.message for item in reversed(prepared) if full_experience_requested(item.message.text)),
            None,
        )
        if message is not None:
            complete = await self._complete_citywalk(invocation, message, snapshot, interaction)
            if isinstance(complete, str):
                return [complete], ()
            if complete is not None:
                candidates = (complete,)
        context = _selection_context(invocation, topic, snapshot, user)
        if previous and all(
            allow_previous(item.message.text, interaction.now, interaction.timezone) for item in prepared
        ):
            context = replace(context, previous_content_refs=previous)
        selected = await self.retrieval.select_memory(invocation, candidates, context, self.budget)
        return self.retrieval.render_selected(selected), selected_refs(selected)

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
            invocation = SkillInvocation(
                frozen.character_id, ModelCall.task(frozen.user_id), frozen.round_id, CancellationToken()
            )
            await complete_owned(self._write(invocation, frozen))
