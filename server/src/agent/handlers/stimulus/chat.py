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
from src.agent.processing.reply_delivery import render_conversation_history
from src.agent.processing.reply_dispatch import ReplyDelivery
from src.agent.processing.reply_materials import ReplyGenerationResult, enrich_reply_drafts, resolve_song_selection
from src.agent.skills.cognitive import (
    AudioUnderstandingSkill,
    ImageUnderstandingSkill,
    JargonRecognitionSkill,
)
from src.agent.skills.invocation import handling_invocation
from src.infrastructure.observability.reply_metrics import chat_phase
from src.infrastructure.observability.stage_timing import stage_timing
from src.utils.enum_type import ConversationSource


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
            with stage_timing(request.request_id, "chat.v2.input"):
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


def _recent_sung_segments(snapshot) -> set[tuple[str, str]]:
    """从近期对话中取出已演唱的歌曲片段，用于本次演唱排除。"""
    sung: set[tuple[str, str]] = set()
    for entry in snapshot.entries:
        content = entry.content
        if isinstance(content, SongContent) and content.segment:
            sung.add((content.song, content.segment))
    return sung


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

    async def _generate_reply(
        self,
        invocation,
        *,
        user_context,
        reply_topic,
        conversation_history,
        memory_hits=None,
        excluded_segments=None,
        on_drafts=None,
    ) -> ReplyGenerationResult:
        invocation.require_user_id()
        if invocation.cancellation.is_cancelled:
            return ReplyGenerationResult()
        with chat_phase("topic"):
            decision = await self._skills.topic_extraction.extract(
                reply_topic, conversation_history=conversation_history
            )
        if invocation.cancellation.is_cancelled:
            return ReplyGenerationResult()
        candidate = (
            await self._skills.singing.select(
                invocation,
                attempts=decision.sing_attempts,
                excluded_segments=excluded_segments,
                emotion_context="\n".join(part for part in (conversation_history, f"当前话题：{reply_topic}") if part),
            )
            if decision.sing_attempts
            else None
        )
        sing_plan, learning_requests = resolve_song_selection(candidate)
        lyrics = ""
        if sing_plan is not None:
            information = self._skills.singing.song_information(
                invocation, song_id=sing_plan[0], segment_id=sing_plan[1]
            )
            if information is None:
                sing_plan = None
            else:
                lyrics = information[2] or ""
        if invocation.cancellation.is_cancelled:
            return ReplyGenerationResult()
        drafts = []
        async with aclosing(
            self._skills.reply.generate(
                invocation.character_id,
                scene="chat",
                user_context=user_context,
                reply_topic=reply_topic,
                conversation_history=conversation_history,
                memory_hits=memory_hits or [],
                fact_hits=[],
                sing_plan=sing_plan,
            )
        ) as stream:
            async for draft in stream:
                if invocation.cancellation.is_cancelled:
                    return ReplyGenerationResult()
                drafts.append(draft)
                if on_drafts is not None and sing_plan is None and draft.sing is None:
                    await on_drafts((draft,))
        return ReplyGenerationResult(
            drafts=enrich_reply_drafts(drafts, sing_plan=sing_plan, lyrics=lyrics),
            learning_requests=learning_requests,
        )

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
        invocation = handling_invocation(request, plans.context)
        invocation.require_user_id()
        snapshot = plans.context.conversation.read()
        user = plans.context.user.read()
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
        learning_requests = ()

        async def generate(on_drafts):
            nonlocal learning_requests
            memory_hits = []
            if memory is not None:
                with chat_phase("retrieval"):
                    memory_hits = await memory.select_chat(
                        invocation, prepared, reply_topic, snapshot, user, request.interaction
                    )
            formal = await self._generate_reply(
                invocation,
                user_context=user,
                reply_topic=reply_topic,
                conversation_history=render_conversation_history(snapshot),
                memory_hits=memory_hits,
                excluded_segments=_recent_sung_segments(snapshot),
                on_drafts=on_drafts,
            )
            learning_requests = formal.learning_requests
            return formal.drafts

        async with round_scope as round_id:
            plans.set_interruptible(True)
            await plans.emit(
                ActionPlanDraft(
                    source_stimulus_ids=pending, actions=(d.StartThinking(action_id=f"{request.request_id}-thinking"),)
                )
            )
            await self._reply.deliver(request, plans, generate, prefix="r", sources=pending, round_id=round_id)
            await self._reply.request_learning(request, plans, learning_requests, sources=pending)
