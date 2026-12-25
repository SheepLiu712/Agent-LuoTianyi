"""聊天处理：单条文本预处理与落库，以及批次回复、反思入口。"""

from contextlib import aclosing, nullcontext
from dataclasses import replace
from datetime import timedelta
from uuid import uuid4

from typing_extensions import assert_never

import src.domain.agent as d
from src.agent.context.models import (
    AudioContent,
    ConversationEntry,
    ImageContent,
    SongContent,
    TextContent,
)
from src.agent.handlers.chat_memory import (
    ChatMemoryPipeline,
    PreparedMemory,
    PreprocessedMemoryBuffer,
    chat_search_text,
    round_message,
)
from src.agent.handlers.reply_skills import ReplySkills
from src.agent.processing.plan_emitter import ActionPlanDraft, PlanEmitter
from src.agent.processing.reply_delivery import formal_reply_entry, render_conversation_history
from src.agent.processing.reply_dispatch import ReplyDelivery, save_formal_entries
from src.agent.skills.cognitive import (
    AudioUnderstandingSkill,
    ImageUnderstandingSkill,
    JargonRecognitionSkill,
)
from src.agent.skills.contracts import SingingCue
from src.agent.skills.invocation import handling_invocation
from src.infrastructure.observability.reply_metrics import chat_phase, chat_trace_id
from src.infrastructure.observability.stage_timing import trace_timing
from src.utils.enum_type import ConversationSource
from src.utils.logger import get_logger


def _report(
    request: d.HandleStimulusRequest, *, consume: bool = False, prepared: d.PreprocessedInput | None = None
) -> d.HandlingReport:
    ids = tuple(s.stimulus_id for s in request.interaction.pending_stimuli)
    return d.HandlingReport(
        request_id=request.request_id,
        trigger_stimulus_id=request.stimulus.stimulus_id,
        basis_interaction_revision=request.interaction.interaction_revision,
        request_status=d.HandlingRequestStatus.COMPLETED,
        considered_pending_stimulus_ids=ids,
        consumed_pending_stimulus_ids=ids if consume else (),
        retained_pending_stimulus_ids=() if consume else ids,
        emitted_plan_ids=(),
        retryable=False,
        error_code=None,
        preprocessed_input=prepared,
    )


class ChatPreprocessingHandler:
    """单刺激预处理和落库；预处理完成不等于消费输入。"""

    def __init__(
        self,
        text_understanding: JargonRecognitionSkill,
        image_understanding: ImageUnderstandingSkill | None = None,
        audio_understanding: AudioUnderstandingSkill | None = None,
        *,
        memory: ChatMemoryPipeline | None = None,
        buffer: PreprocessedMemoryBuffer | None = None,
    ) -> None:
        """注入文本线索提取与可选的受控图片理解技能。"""
        self._text_understanding = text_understanding
        self._image_understanding = image_understanding
        self._audio_understanding = audio_understanding
        if (memory is None) != (buffer is None):
            raise ValueError("聊天预处理必须同时注入记忆链和候选缓存")
        self._memory, self._buffer = memory, buffer

    async def handle(self, request: d.HandleStimulusRequest, plans: PlanEmitter) -> d.HandlingReport:
        """文本先理解并落库，再返回 READY 结果；不交付计划，不消费本批输入。"""
        if isinstance(request.stimulus, (d.TextMessage, d.ImageMessage, d.VoiceMessage)):
            with trace_timing(chat_trace_id(request.request_id), "chat.v2.input"):
                return await self._prepare(request, plans)
        return await self._prepare(request, plans)

    async def _prepare(self, request, plans):
        stimulus = request.stimulus
        # Conversation timestamps are stored as naive server-local time. Agent replies
        # use the same convention, so convert the UTC interaction clock first.
        fact_time = request.interaction.now.astimezone().replace(tzinfo=None) + timedelta(
            microseconds=request.interaction.interaction_revision * 10
        )
        match stimulus:
            case d.TextMessage():
                terms = self._text_understanding.recognize(stimulus.text)
                entry = ConversationEntry(
                    entry_id=stimulus.message_uuid or str(uuid4()),
                    history_epoch=stimulus.history_epoch,
                    timestamp=fact_time,
                    source=ConversationSource.USER.value,
                    content=TextContent(stimulus.text, terms),
                )
            case d.ImageMessage():
                if self._image_understanding is None:
                    raise RuntimeError("Image understanding skill is not configured")
                owner_user_id = request.interaction.user_id
                if owner_user_id is None:
                    raise RuntimeError("Image stimulus requires an authenticated user")
                media, description = await self._image_understanding.understand(
                    stimulus.media_ref,
                    owner_user_id=owner_user_id,
                    call=handling_invocation(request, plans.context, allow_client=True).model_call,
                )
                machine_text = f"[图片理解]: {description}"
                terms = self._text_understanding.recognize(machine_text)
                entry = ConversationEntry(
                    entry_id=stimulus.message_uuid or str(uuid4()),
                    history_epoch=stimulus.history_epoch,
                    timestamp=fact_time,
                    source=ConversationSource.USER.value,
                    content=ImageContent(
                        text=machine_text,
                        mime_type=media.mime_type,
                        terms=terms,
                        media_id=stimulus.media_ref.media_id,
                    ),
                )
            case d.VoiceMessage():
                if self._audio_understanding is None:
                    raise RuntimeError("Audio understanding skill is not configured")
                if stimulus.media_ref is None:
                    raise RuntimeError("Voice stimulus requires persisted audio media")
                owner_user_id = request.interaction.user_id
                if owner_user_id is None:
                    raise RuntimeError("Voice stimulus requires an authenticated user")
                media, status, result = await self._audio_understanding.understand(
                    stimulus.media_ref,
                    owner_user_id=owner_user_id,
                    call=handling_invocation(request, plans.context, allow_client=True).model_call,
                )
                audio = AudioContent(
                    media_id=stimulus.media_ref.media_id,
                    mime_type=media.mime_type,
                    duration_ms=stimulus.duration_ms,
                    understanding_status=status,
                    transcript=result.transcript,
                    emotion=result.emotion,
                    sound_description=result.sound_description,
                )
                entry = ConversationEntry(
                    entry_id=stimulus.message_uuid,
                    history_epoch=stimulus.history_epoch,
                    timestamp=fact_time,
                    source=ConversationSource.USER.value,
                    content=audio,
                )
            case d.UserTyping() | d.ImageSelectionOpened() | d.ImageSelectionClosed() | d.TouchInteraction():
                return _report(request)
            case unreachable:
                assert_never(unreachable)
        await plans.context.conversation.append((entry,))
        await self._prepare_memory(request, plans, entry)
        prepared = d.PreprocessedInput(
            stimulus_id=stimulus.stimulus_id,
            text=entry.content.text,
            conversation_entry_ids=(entry.entry_id,),
        )
        return _report(request, prepared=prepared)

    async def _prepare_memory(self, request, plans, entry):
        if self._memory is None:
            return
        invocation = handling_invocation(request, plans.context)
        message = round_message(entry, "user", invocation.require_user_id())
        query = chat_search_text(entry, plans.context.conversation.read())
        candidates = await self._memory.search(invocation, query, request.interaction, entry.content.text)
        self._buffer.put(plans.context, request.stimulus.stimulus_id, PreparedMemory(candidates, message))


def _recent_sung_segments(snapshot) -> tuple[tuple[str, str], ...]:
    return tuple(
        (content.song, content.segment)
        for entry in snapshot.entries
        if entry.source == ConversationSource.AGENT.value
        and isinstance(content := entry.content, SongContent)
        and content.segment
    )


class ChatReplyHandler:
    """到期批次回复：生成回复、落库并交付有序 Say/Sing 计划。"""

    def __init__(
        self,
        skills: ReplySkills,
        *,
        buffer: PreprocessedMemoryBuffer | None = None,
        reply: ReplyDelivery | None = None,
    ) -> None:
        """注入具名回复能力以及可选的明确记忆识别与提交能力。"""
        self._skills = skills
        self._reply = reply or ReplyDelivery()
        if (skills.memory is None) != (buffer is None):
            raise ValueError("聊天回复必须同时注入记忆链和候选缓存")
        self._buffer = buffer

    async def handle(self, request: d.HandleStimulusRequest, plans: PlanEmitter) -> d.HandlingReport:
        """按接收顺序把整批输入作为一次回复：召回→生成→落库→交付计划，并按 ID 消费。"""
        pending = tuple(s.stimulus_id for s in request.interaction.pending_stimuli)
        reply_topic = "\n".join(
            item.text.strip() for item in request.prepared_inputs if item.text and item.text.strip()
        )
        if reply_topic:
            await self._reply_to_batch(request, plans, pending, reply_topic)
        await self._emit_maintenance(plans, request, pending)
        if self._buffer is not None and not request.cancellation.is_cancelled:
            self._buffer.discard(plans.context, request.prepared_inputs)
        return replace(_report(request, consume=True), emitted_plan_ids=tuple(plans.accepted_ids))

    @staticmethod
    async def _emit_maintenance(
        plans: PlanEmitter,
        request: d.HandleStimulusRequest,
        pending: tuple[str, ...],
    ) -> None:
        """在本次 InteractionDeadline 的所有回复计划之后追加阈值维护计划。"""
        await plans.emit(
            ActionPlanDraft(
                source_stimulus_ids=pending,
                actions=(
                    d.CognitiveMaintenance(
                        action_id=f"{request.request_id}-maintenance",
                        reason=d.MaintenanceReason.COMPACTION_THRESHOLD,
                    ),
                ),
            )
        )

    async def _reply_to_batch(self, request, plans, pending, reply_topic) -> None:
        invocation = handling_invocation(request, plans.context, allow_client=True)
        invocation.require_user_id()
        snapshot = plans.context.conversation.read()
        user = await plans.context.user.current()
        memory = self._skills.memory
        prepared = self._buffer.collect(plans.context, request.prepared_inputs) if self._buffer is not None else ()
        if memory is not None:
            prepared = await memory.unsettled_inputs(invocation, prepared)
            if not prepared:
                return
            reply_topic = "\n".join(item.message.text.strip() for item in prepared)
        round_scope = (
            memory.round(
                invocation,
                request.request_id,
                kind="chat_round",
                occurred_at=prepared[0].message.occurred_at,
                user_messages=tuple(item.message for item in prepared),
            )
            if memory is not None
            else nullcontext()
        )
        async with round_scope as round_id:
            plans.set_interruptible(True)
            await plans.emit(
                ActionPlanDraft(
                    source_stimulus_ids=pending, actions=(d.StartThinking(action_id=f"{request.request_id}-thinking"),)
                )
            )
            refs = await self._respond(
                invocation, request, plans, pending, round_id, reply_topic, snapshot, user, prepared
            )
        if memory is not None and not request.cancellation.is_cancelled:
            plans.check_active()
            plans.context.recalled_memory.replace_previous(refs)

    async def _respond(self, invocation, request, plans, pending, round_id, topic, snapshot, user, prepared):
        history = render_conversation_history(snapshot)
        with chat_phase("topic"):
            intent = await self._skills.singing_decision.decide(topic, conversation_history=history)
        plans.check_active()
        memory_hits, refs = [], ()
        if self._skills.memory is not None:
            with chat_phase("retrieval"):
                memory_hits, refs = await self._skills.memory.select_chat(
                    invocation,
                    prepared,
                    topic,
                    snapshot,
                    user,
                    request.interaction,
                    plans.context.recalled_memory.previous,
                )
        plans.check_active()
        singing_context = None
        resolution = None
        if intent.wants_singing:
            resolution = await self._skills.singing_planner.plan(
                invocation,
                reply_topic=topic,
                conversation_history=history,
                memory_hits=memory_hits,
                recent_sung_segments=_recent_sung_segments(snapshot),
            )
            singing_context = resolution
        elif intent.asks_singing_capability:
            singing_context = tuple(song.display() for song in self._skills.singing.catalog(invocation))
        plans.check_active()

        stream = self._skills.reply.generate(
            invocation.character_id,
            call=invocation.model_call,
            user_context=user,
            reply_topic=topic,
            conversation_history=history,
            memory_hits=memory_hits,
            singing_context=singing_context,
        )
        await self._deliver_reply(request, plans, pending, round_id, stream, resolution)
        return refs

    async def _deliver_reply(self, request, plans, pending, round_id, stream, resolution):
        """引导语即时交付，演唱及其后文等生成完整且协议校验成功后再提交。"""
        after_song = None

        async def generate(on_drafts):
            nonlocal after_song
            drafts = []
            async with aclosing(stream):
                async for draft in stream:
                    if isinstance(draft, SingingCue):
                        after_song = []
                    elif after_song is not None:
                        after_song.append(draft)
                    else:
                        drafts.append(draft)
                        await on_drafts((draft,))
            return tuple(drafts)

        drafts = await self._reply.deliver(request, plans, generate, prefix="r", sources=pending, round_id=round_id)
        plans.check_active()
        if resolution is not None and resolution.kind in ("sing", "request_learning"):
            # 已验真的演唱本身可交付，歌词过滤后可以只唱不说。学歌仍需文字答复。
            if resolution.kind == "request_learning" and not any(
                draft.content.strip() and draft.sound_content.strip() for draft in (*drafts, *(after_song or ()))
            ):
                get_logger(__name__).error("唱歌请求缺少可交付的文字回复 request_id=%s", request.request_id)
                raise ValueError("唱歌请求缺少可交付的文字回复")
            if resolution.kind == "sing" and after_song is None:
                raise ValueError("未收到演唱占位符")
            plans.set_interruptible(False)
            await self._emit_singing(request, plans, pending, round_id, resolution)
            if after_song:
                await self._reply.commit_chat(
                    request, plans, after_song, prefix="after-song-", sources=pending, round_id=round_id
                )

    @staticmethod
    async def _emit_singing(request, plans, pending, round_id, resolution):
        if resolution.kind == "sing":
            segment = resolution.segment
            content = f"唱了《{segment.title}》\n{segment.lyrics}".strip()
            entry = formal_reply_entry(SongContent(content, segment.song_id, segment.segment_id))
            action = d.Sing(
                action_id=f"{request.request_id}-sing",
                song_id=segment.song_id,
                segment_id=segment.segment_id,
                expression=d.ChangeExpression(expression_id="sing"),
                content=content,
                message_id=entry.entry_id,
            )
            await save_formal_entries(plans.context.conversation, (entry,), round_id)
        else:
            action = d.RequestSongLearning(
                action_id=f"{request.request_id}-learn",
                song_id=resolution.song_name,
                dedup_key=f"song-learning:{plans.context.identity.character_id}:{resolution.song_name}",
            )
        await plans.emit(ActionPlanDraft(source_stimulus_ids=pending, actions=(action,)))
