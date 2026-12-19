"""Realtime call interaction coordinator.

The stage deliberately speaks only in Agent, ledger, provider, and transport
contracts.  Wire sequencing and provider SDK details belong to the adapter
and realtime-speech implementations respectively.
"""

from __future__ import annotations

import asyncio
import inspect
import math
import time
from collections import OrderedDict, deque
from collections.abc import Awaitable, Callable
from dataclasses import dataclass, replace
from datetime import datetime, timedelta, timezone
from typing import Any
from uuid import uuid4
from zoneinfo import ZoneInfo

import src.domain.agent as d
from src.agent.context import ContextFactory, ConversationMode, InteractionContext
from src.agent.proactive_timer import ProactivePolicy
from src.domain.call import (
    CallAudioSemantic,
    CallEndingResult,
    CallEndReason,
    CallFinalSnapshot,
    CallFinalTurn,
    CallOutcome,
    CallReplyStatus,
    CallState,
    CallTerminalFacts,
    fallback_call_summary,
)
from src.domain.call.contracts import CallConfirmedSegment, CallMaintenanceSnapshot
from src.domain.call.omni import (
    AudioFrame,
    InstructionText,
    MemoryLookupRequested,
    MemoryLookupResult,
    OmniSession,
    ReplyFinished,
    ReplySegment,
    ReplyStarted,
    SpeechStarted,
    SpeechStopped,
    TranscriptFinal,
)
from src.domain.call.terminal import CallTerminated
from src.domain.stage.lifecycle import (
    StageEndReason,
    StageInitializationOwner,
    StageRetentionChanged,
    StageTerminationOwner,
    StageTerminationResult,
)
from src.infrastructure.observability.call_latency import call_latency
from src.infrastructure.observability.call_metrics import (
    CallMetric,
    CallMetricName,
    CallMetricResult,
    CallMetricStatus,
)
from src.infrastructure.observability.call_reply_timing import CallReplyTiming, reply_timing_scope
from src.infrastructure.observability.reply_metrics import record_duration
from src.infrastructure.observability.stage_timing import stage_timing
from src.infrastructure.persistence.call_sessions.repository import CallSessionRecord, CallSessionRepository
from src.utils.logger import get_logger
from src.utils.owned_operation import complete_owned

from .._lifecycle import StageLifetime
from ._call_history import CallHistory
from ._call_playback import CallPlaybackCoordinator, PlaybackCompletion, PlaybackSettlementError
from ._call_records import PreparedCall
from ._call_warning import CallWarning, WarningState
from .call_lifecycle import CallLifecycle


def bind_call_stage_creator(
    *,
    get_agent,
    get_context_factory,
    call_sessions,
    conversation_service,
    call_maintenance_batches,
    speech_factory,
    output_sink,
    call_metrics=None,
    monotonic=time.monotonic,
    wall_clock=None,
) -> Callable[..., Awaitable[CallStage]] | None:
    """预绑定固定资源；缺少创建或结算依赖时返回 None，禁止通话接入。"""
    required = (
        get_agent,
        get_context_factory,
        call_sessions,
        conversation_service,
        call_maintenance_batches,
        speech_factory,
        output_sink,
    )
    if any(resource is None for resource in required):
        return None

    async def _create(prepared: PreparedCall, **lifecycle) -> CallStage:
        return await CallStage.create(
            record=prepared._record,
            agent=get_agent(prepared.character_id),
            context_factory=get_context_factory(prepared.character_id),
            call_sessions=call_sessions,
            conversation_service=conversation_service,
            call_maintenance_batches=call_maintenance_batches,
            speech_factory=speech_factory,
            output_sink=output_sink,
            call_metrics=call_metrics,
            monotonic=monotonic,
            wall_clock=wall_clock,
            **lifecycle,
        )

    return _create


@dataclass(frozen=True, slots=True)
class CallStageOwnership:
    """一次通话的交互身份、原建立期限和所有权代次。"""

    call_id: str
    user_id: str
    character_id: str
    client_request_id: str
    setup_deadline: float
    generation: int


@dataclass(frozen=True, slots=True)
class CallStateChanged:
    call_id: str
    state: CallState
    client_request_id: str
    connected_at: datetime | None = None


@dataclass(frozen=True, slots=True)
class CallReplyFailed:
    call_id: str


@dataclass(frozen=True, slots=True)
class CallOutput:
    output: d.AgentOutput


@dataclass(frozen=True, slots=True)
class CallPlaybackStop:
    response_id: str
    stream_ids: tuple[int, ...]


@dataclass(frozen=True, slots=True)
class CallStreamStarted:
    """声明业务音频流及其格式，不包含传输序号。"""

    response_id: str
    stream_id: int
    audio_format: d.AudioFormat


@dataclass(frozen=True, slots=True)
class CallPCM:
    """一段待交付的音频内容及业务流身份。"""

    response_id: str
    stream_id: int
    payload: bytes
    final: bool


CallStageOutput = (
    CallStateChanged | CallReplyFailed | CallOutput | CallTerminated | CallStreamStarted | CallPCM | CallPlaybackStop
)


@dataclass(frozen=True, slots=True)
class CallIngressReceipt:
    call_id: str
    direction: str
    seq: int
    fingerprint: bytes


@dataclass(slots=True)
class _Response:
    turn_seq: int | None
    provisional: bool
    generation: int
    stream_id: int | None = None
    message_completed: bool = False
    playback_completed: bool = False
    failed: bool = False
    settled: asyncio.Event | None = None
    audio_started_at: float | None = None
    formal_text: str | None = None
    request_id: str | None = None
    confirmation_started: bool = False
    confirmed: bool = False


@dataclass(frozen=True, slots=True)
class _QueuedPlan:
    plan: d.ActionPlan
    token: d.CancellationToken
    turn_seq: int | None
    barriers: tuple[str, ...]


class _CallOutputPermit:
    def __init__(self, stage: "CallStage", response_ids: frozenset[str], generation: int) -> None:
        self._stage = stage
        self._response_ids = response_ids
        self._generation = generation

    def allows(self, response_id: str) -> bool:
        return (
            response_id in self._response_ids
            and self._generation == self._stage._generation
            and response_id not in self._stage._tombstones
            and not self._stage.termination_requested
            and self._stage.state not in {CallState.ENDING, CallState.ENDED, CallState.FAILED, CallState.DECLINED}
        )


@dataclass(slots=True)
class _Turn:
    semantic: str
    status: CallReplyStatus = CallReplyStatus.NOT_STARTED
    formal_text: str | None = None
    started_at: float = 0.0
    started_at_timestamp: str = ""
    speech_ended_at: float | None = None
    speech_ended_timestamp: str | None = None
    recognized_at: float | None = None
    first_audio_recorded: bool = False
    first_audio_disqualified: bool = False
    reply_turn_seq: int | None = None
    confirmed_text: str | None = None


class CallStage:
    """Owns one call's lifecycle, serial Agent plans, and temporary resources."""

    def __init__(
        self,
        *,
        ownership: CallStageOwnership,
        record: CallSessionRecord,
        agent: Any,
        context_factory: ContextFactory,
        call_sessions: CallSessionRepository,
        speech_factory: object,
        output_sink: Callable[[str, CallStageOutput], Awaitable[None]],
        save_history: Callable[..., Awaitable[object]] | None = None,
        own_termination: StageTerminationOwner | None = None,
        own_initialization: StageInitializationOwner | None = None,
        finish_source_interaction=None,
        retention_changed: StageRetentionChanged | None = None,
        call_metrics: Any | None = None,
        monotonic: Callable[[], float] = time.monotonic,
        wall_clock: Callable[[], datetime] | None = None,
        config: dict[str, object] | None = None,
        connection_available: bool = True,
    ) -> None:
        if str(record.call_id) != ownership.call_id:
            raise ValueError("call ownership does not match record")
        if record.user_id != ownership.user_id or record.character_id != ownership.character_id:
            raise ValueError("call ownership identity does not match record")
        self._ownership, self._record = ownership, record
        self._agent, self._context_factory, self._repository = agent, context_factory, call_sessions
        self._speech_factory, self._output_sink = speech_factory, output_sink
        self._finish_source_interaction = finish_source_interaction
        self._save_history = save_history
        self._retention_changed = retention_changed
        self._call_metrics = call_metrics
        self._monotonic = monotonic
        self._wall_clock = wall_clock or (lambda: datetime.now(timezone.utc))
        settings = {} if config is None else config
        self._pcm_capacity = int(settings.get("pcm_queue_capacity", 64))
        self._receipt_capacity = int(settings.get("receipt_capacity", 4096))
        self._terminal_delivery_timeout = float(settings.get("terminal_delivery_timeout", 1.0))
        self._time_limit_seconds = float(settings.get("time_limit_seconds", 30 * 60))
        self._time_limit_warning_seconds = float(settings.get("time_limit_warning_seconds", 30))
        if self._pcm_capacity <= 0:
            raise ValueError("pcm_queue_capacity must be positive")
        if self._receipt_capacity <= 0:
            raise ValueError("receipt_capacity must be positive")
        if not math.isfinite(self._terminal_delivery_timeout) or self._terminal_delivery_timeout <= 0:
            raise ValueError("terminal_delivery_timeout must be positive and finite")
        if not math.isfinite(self._time_limit_seconds) or self._time_limit_seconds <= 0:
            raise ValueError("time_limit_seconds must be positive and finite")
        if (
            not math.isfinite(self._time_limit_warning_seconds)
            or self._time_limit_warning_seconds < 0
            or self._time_limit_warning_seconds >= self._time_limit_seconds
        ):
            raise ValueError("time_limit_warning_seconds must be nonnegative and less than time_limit_seconds")
        self._lifecycle = CallLifecycle()
        self._context: InteractionContext | None = None
        self._provider: OmniSession | None = None
        self._provider_close_task: asyncio.Task[None] | None = None
        self._pcm: asyncio.Queue[AudioFrame] = asyncio.Queue(self._pcm_capacity)
        self._pcm_capacity_changed = asyncio.Event()
        self._pcm_buffered_bytes = 0
        self._receipts: OrderedDict[tuple[str, str, int], bytes] = OrderedDict()
        self._item_turns: dict[str, int] = {}
        self._model_replies: dict[str, tuple[int | None, int]] = {}
        self._generating: set[str] = set()
        self._model_started_at: dict[str, float] = {}
        self._cancelled_replies: set[str] = set()
        self._tool_calls: dict[str, str] = {}
        self._tool_results: set[str] = set()
        self._segment_keys: set[tuple[str, int]] = set()
        self._segment_models: dict[str, tuple[str, int]] = {}
        self._provider_audio_sequence = 0
        self._plans: deque[_QueuedPlan] = deque()
        self._request_tokens: set[d.CancellationToken] = set()
        self._reply_timings: dict[str, CallReplyTiming] = {}
        self._latency_v2_seen = set()
        self._latency_invalidated: set[str] = set()
        self._handle_tasks: set[asyncio.Task[Any]] = set()
        self._execution_tokens: set[d.CancellationToken] = set()
        self._tasks: set[asyncio.Task[Any]] = set()
        self._pcm_task: asyncio.Task[Any] | None = None
        self._events_task: asyncio.Task[Any] | None = None
        self._provider_failure_task: asyncio.Task[Any] | None = None
        self._realize_task: asyncio.Task[Any] | None = None
        self._proactive_timer = agent.create_proactive_timer(
            user_id=ownership.user_id,
            on_due=self._on_speech_due,
            policy=ProactivePolicy(
                settings.get("proactive_idle_seconds", 5.0),
                settings.get("proactive_half_life_seconds", 15.0),
                settings.get("proactive_threshold", 0.0),
            ),
            initial_opportunity=True,
            monotonic=monotonic,
        )
        self._proactive_reply_ready = False
        self._proactive_realized_turns: set[int] = set()
        self._proactive_reply_failed = False
        self._proactive_empty_turns: set[int] = set()
        self._time_limit_task: asyncio.Task[Any] | None = None
        self._time_limit_changed = asyncio.Event()
        self._warning = CallWarning()
        self._playback = CallPlaybackCoordinator(monotonic=monotonic)
        self._revision = 0
        self._turns: dict[int, _Turn] = {}
        self._reply_failures = 0
        self._failed_reply_requests: set[str] = set()
        self._unfinished_turns: set[int] = set()
        self._completed_items: set[str] = set()
        self._awaiting_transcript: set[str] = set()
        self._fact_tasks: set[asyncio.Task[Any]] = set()
        self._fact_tail: asyncio.Task[Any] | None = None
        self._fact_error: Exception | None = None
        self._output_schedule: asyncio.Task[Any] | None = None
        self._user_speaking = False
        self._request_turn: dict[str, int | None] = {}
        self._started = False
        self._termination_reason: CallEndReason | None = None
        self._final: CallFinalSnapshot | None = None
        self._active_response_id: str | None = None
        self._responses: dict[str, _Response] = {}
        self._tombstones: set[str] = set()
        self._generation = 0
        self._active_speech_item_id: str | None = None
        self._next_stream_id = 1
        self._pending_send = 0
        self._connected_monotonic: float | None = None
        self._first_disconnect_monotonic: float | None = None
        self._recovery_deadline: float | None = None
        self._pending_end_reason: CallEndReason | None = None
        self._transition_lock = asyncio.Lock()
        self._lifecycle_lock = asyncio.Lock()
        self._transport_abort_task: asyncio.Task[Any] | None = None
        self._aborting_transport = False
        self._reconnect_count = 0
        self._connection_available = connection_available
        self._pending_answer: d.AnswerCall | None = None
        self._connection_generation = 0
        self._terminal = None
        self._resource_error = None
        self._finalization_error = None
        self._lifetime = StageLifetime(self, own_initialization=own_initialization, own_termination=own_termination)
        self._lifetime.initialize(self._start)
        self._setup_timer = self._track(asyncio.create_task(self._watch_setup()))

    @classmethod
    async def create(cls, *, conversation_service, call_maintenance_batches, **kwargs: object) -> "CallStage":
        """装配本次结算并返回 PREPARING Stage；同时启动唯一耗时初始化任务。"""
        stage = cls(**kwargs)
        history = CallHistory(
            call_sessions=stage._repository,
            conversation_service=conversation_service,
            call_metrics=stage._call_metrics,
        )
        stage._save_history = history.save
        return stage

    @property
    def state(self) -> CallState:
        return self._lifecycle.snapshot.state

    @property
    def context(self) -> InteractionContext | None:
        return self._context

    @property
    def snapshot(self) -> CallFinalSnapshot | None:
        return self._final

    @property
    def tasks(self) -> tuple[asyncio.Task[Any], ...]:
        return tuple(task for task in self._tasks | self._fact_tasks if not task.done())

    @property
    def termination_requested(self) -> bool:
        return self._termination_reason is not None

    @property
    def call_id(self) -> str:
        """返回本次呼叫稳定的身份。"""
        return str(self._record.call_id)

    @property
    def user_id(self) -> str:
        """返回呼叫所属用户。"""
        return self._record.user_id

    @property
    def character_id(self) -> str:
        """返回呼叫所属角色。"""
        return self._record.character_id

    @property
    def client_request_id(self) -> str:
        """返回原始建立请求身份，重连不产生新请求。"""
        return self._ownership.client_request_id

    @property
    def interaction_id(self) -> str:
        return self.call_id

    @property
    def lifecycle_state(self):
        return self._lifetime.state

    @property
    def interaction_ended(self):
        return self._lifetime.interaction_ended

    async def start(self) -> None:
        await self._lifetime.start()

    async def _watch_setup(self):
        while self._monotonic() < self._ownership.setup_deadline:
            await asyncio.sleep(self._ownership.setup_deadline - self._monotonic())
        if self.state in {CallState.PREPARING, CallState.RINGING}:
            self._request_call_end(CallEndReason.SETUP_TIMEOUT)

    def can_reconnect(self) -> bool:
        """检查准备期原期限或接通后恢复期限，不改变交互状态。"""
        if self.termination_requested or self.interaction_ended:
            return False
        if self.state in {CallState.PREPARING, CallState.RINGING}:
            return not self._setup_expired()
        return self.can_resume()

    async def reconnect(self) -> bool:
        """实际绑定时重新校验业务期限，恢复连接而不重新初始化。"""
        if not self.can_reconnect():
            return False
        if self.state in {CallState.PREPARING, CallState.RINGING}:
            await self.set_connection_available(True)
            return True
        return await self.resume()

    async def _start(self) -> None:
        try:
            self._require_setup_time()
            if self.termination_requested:
                raise asyncio.CancelledError
            requested_at = self._record.requested_at.replace(tzinfo=None)
            self._context = await self._await_setup(
                self._context_factory.create(
                    self._ownership.call_id,
                    mode=ConversationMode.CALL,
                    user_id=self._record.user_id,
                    requested_at=requested_at,
                ),
                cleanup=lambda context: context.close(),
            )
            provider = await self._await_setup(
                self._agent.open_omni_session(
                    self._context,
                    self._record.call_id,
                    remaining_setup_time=self._remaining_setup_time,
                    on_session_created=self._own_provider,
                ),
            )
            if provider is not self._provider:
                raise RuntimeError("provider returned a different session from its owned handle")
            if self._finish_source_interaction is not None:
                await self._await_setup(self._finish_source_interaction(self))
            await self._transition(CallState.RINGING)
            self._require_setup_time()
            self._started = True
            self._pcm_task = self._track(asyncio.create_task(self._drain_pcm(), name="call-pcm"))
            self._events_task = self._track(asyncio.create_task(self._consume_events(), name="call-speech-events"))
            self._spawn_handle(self._submit_stimulus(self._answer_requested()), name="call-answer-request")
        except asyncio.CancelledError:
            raise
        except BaseException as error:
            if self._termination_reason is None:
                self._termination_reason = (
                    CallEndReason.SETUP_TIMEOUT
                    if isinstance(error, (TimeoutError, asyncio.TimeoutError))
                    else CallEndReason.SYSTEM_FAILURE
                )
            raise

    def accept_pcm(self, receipt: CallIngressReceipt, payload: bytes) -> bool:
        """Accept one transport-ordered PCM frame without retaining its payload in receipts."""
        if not self._valid_pcm(receipt, payload):
            return False
        key = (receipt.call_id, receipt.direction, receipt.seq)
        prior = self._receipts.get(key)
        if prior is not None:
            self._receipts.move_to_end(key)
            return prior == receipt.fingerprint
        if self.termination_requested or self.state is not CallState.ACTIVE:
            return False
        self._provider_audio_sequence += 1
        try:
            self._pcm.put_nowait(
                AudioFrame(payload, "pcm_s16le", 16000, 1, self._provider_audio_sequence, time.monotonic_ns())
            )
        except asyncio.QueueFull:
            self._provider_audio_sequence -= 1
            return False
        self._pcm_buffered_bytes += len(payload)
        self._receipts[key] = receipt.fingerprint
        if len(self._receipts) > self._receipt_capacity:
            self._receipts.popitem(last=False)
        return True

    async def wait_pcm_capacity(self) -> None:
        """协议层在队列满后等待业务容量变化，不依赖客户端再发送一帧。"""
        if self._pcm.full() and not self.termination_requested:
            call_latency("input.audio_capacity_wait", self.call_id, buffered_bytes=self._pcm_buffered_bytes)
        while self._pcm.full() and not self.termination_requested:
            self._pcm_capacity_changed.clear()
            await self._pcm_capacity_changed.wait()

    async def apply_answer(self, action: d.AnswerCall) -> bool:
        """Consume the Stage-owned answer action once it has been produced by Agent integration."""
        if not isinstance(action, d.AnswerCall) or action.call_id != self._record.call_id:
            return False
        if self.termination_requested or self.state is not CallState.RINGING:
            return False
        await self._apply_answer(action)
        return True

    def register_playback(self, response_id: str, stream_id: int) -> None:
        if response_id in self._tombstones:
            raise PlaybackSettlementError("interrupted response cannot register playback")
        self._playback.register_stream(response_id, stream_id)
        self._refresh_proactive_timer()

    def playback_final(self, response_id: str, stream_id: int) -> None:
        self._playback.mark_final_sent(response_id, stream_id)

    def _record_latency_v2(self, turn_seq, phase, start, end=None, status="success"):
        if turn_seq is None or (turn_seq, phase) in self._latency_v2_seen:
            return
        self._latency_v2_seen.add((turn_seq, phase))
        record_duration(
            f"call:{self.call_id}:{turn_seq}",
            f"call.v2.{phase}",
            start,
            self._monotonic() if end is None else end,
            status=status,
        )

    def audio_acknowledged(self, response_id: str) -> None:
        response = self._responses.get(response_id)
        if response is None:
            return
        timing = self._reply_timings.get(response.request_id)
        if timing is not None:
            timing.acknowledged(response_id)
        seq = response.turn_seq
        turn = self._turns.get(seq)
        if turn is None or turn.speech_ended_at is None or (seq, "ack") in self._latency_v2_seen:
            return
        ack_at = self._monotonic()
        self._record_latency_v2(seq, "ack", turn.speech_ended_at, ack_at)
        self._record_latency_v2(seq, "terminal", ack_at, ack_at)
        synthesized_at = timing.first_packet_synthesized_at if timing is not None else None
        if synthesized_at is not None and synthesized_at <= ack_at:
            self._record_latency_v2(seq, "tts_to_ack", synthesized_at, ack_at)

    def audio_sent(self, response_id: str) -> None:
        """接纳非空 PCM 的网络发送成功通知，按正式轮次记录一次首音频耗时。"""
        response = self._responses.get(response_id)
        if (
            response is None
            or response.generation != self._generation
            or response_id in self._tombstones
            or self.state is not CallState.ACTIVE
        ):
            return
        timing = self._reply_timings.get(response.request_id)
        if timing is not None:
            timing.delivered(response_id)
        turn = self._turns.get(response.turn_seq)
        if turn is None or turn.first_audio_recorded or turn.first_audio_disqualified or turn.speech_ended_at is None:
            return
        turn.first_audio_recorded = True
        self._record_metric(
            CallMetricName.FIRST_AUDIO,
            duration_ms=max(0, (self._monotonic() - turn.speech_ended_at) * 1000),
            labels={"result": CallMetricResult.SUCCEEDED.value, "measurement": "provider_speech_stopped_to_first_sent"},
            start_ts=turn.speech_ended_timestamp,
        )

    def playback_completed(self, response_id: str, stream_id: int) -> PlaybackCompletion:
        result = self._playback.complete_playback(response_id, stream_id)
        call_latency(
            "audio.playback_completed",
            self.call_id,
            response_id=response_id,
            stream_id=stream_id,
            measurement="whole_stream_completion_not_first_audio",
        )
        response = self._responses.get(response_id)
        if response is not None:
            response.playback_completed = True
        self._settle_response_if_complete(response_id)
        self._refresh_proactive_timer()
        self._finish_pending_end_if_ready()
        return result

    def playback_stopped(self, response_id: str, stream_id: int) -> bool:
        result = self._playback.settle_stopped_stream(response_id, stream_id)
        self._record_metric(
            CallMetricName.STOP_CONFIRMATION,
            duration_ms=0,
            status=CallMetricStatus.SUCCESS if result else CallMetricStatus.ERROR,
            labels={
                "result": CallMetricResult.SUCCEEDED.value if result else CallMetricResult.FAILED.value,
                **({} if result else {"error_code": "STOP_CONFIRMATION_REJECTED"}),
            },
        )
        self._settle_response_if_complete(response_id)
        self._refresh_proactive_timer()
        self._finish_pending_end_if_ready()
        return result

    async def disconnect(self) -> None:
        async with self._lifecycle_lock:
            if self.state is not CallState.ACTIVE:
                return
            disconnected_at = self._now()
            disconnected_monotonic = self._monotonic()
            # A turn whose reply crosses a transport disconnect cannot prove a
            # continuous first-audio delivery path. Do not turn its later
            # buffered or replayed output into a successful latency sample.
            for turn in self._turns.values():
                if not turn.first_audio_recorded:
                    turn.first_audio_disqualified = True
            # 状态转换会先发布内存状态，再等待账本写入；此时新连接已能申请恢复。
            self._recovery_deadline = disconnected_monotonic + 3.0
            await self._transition_or_close(CallState.RECONNECTING, ledger_facts={"disconnected_at": disconnected_at})
            self._time_limit_changed.set()
            if self._first_disconnect_monotonic is None:
                self._first_disconnect_monotonic = disconnected_monotonic
            self._reconnect_count += 1
            self._proactive_reply_ready |= self._proactive_timer.running
            self._proactive_timer.stop_timer()
            if self._retention_changed is not None:
                self._report_retention(self._recovery_deadline)

    async def set_connection_available(self, available: bool) -> None:
        self._connection_available = available
        if not available and self.state is CallState.ACTIVE:
            await self.disconnect()
            return
        if available and self.state is CallState.RINGING and self._pending_answer is not None:
            answer = self._pending_answer
            self._pending_answer = None
            await self._apply_answer(answer)

    async def resume(self) -> bool:
        timed_out = False
        async with self._lifecycle_lock:
            if self._termination_reason is not None:
                return False
            if self.state is not CallState.RECONNECTING:
                return False
            if self._recovery_deadline is None or self._monotonic() >= self._recovery_deadline:
                self._record_metric(
                    CallMetricName.RECONNECT,
                    duration_ms=0,
                    status=CallMetricStatus.ERROR,
                    numeric={"reconnect_count": self._reconnect_count},
                    labels={"result": CallMetricResult.TIMEOUT.value, "error_code": "RECONNECT_TIMEOUT"},
                )
                timed_out = True
            else:
                if self._retention_changed is not None:
                    self._report_retention(None)
                self._first_disconnect_monotonic = None
                self._recovery_deadline = None
                await self._transition_or_close(CallState.ACTIVE)
                self._time_limit_changed.set()
                self._schedule_output()
                self._playback.restore_silence_after_reconnect(started_at=self._monotonic())
                self._refresh_proactive_timer()
                self._record_metric(
                    CallMetricName.RECONNECT,
                    duration_ms=0,
                    numeric={"reconnect_count": self._reconnect_count},
                    labels={"result": CallMetricResult.SUCCEEDED.value},
                )
                return True
        if timed_out:
            self._request_call_end(CallEndReason.RECOVERY_TIMEOUT)
        return False

    def can_resume(self) -> bool:
        return (
            self._termination_reason is None
            and self.state is CallState.RECONNECTING
            and self._recovery_deadline is not None
            and self._monotonic() < self._recovery_deadline
        )

    def _request_call_end(self, reason: CallEndReason) -> None:
        if self._termination_reason is None:
            self._termination_reason = reason
        generic = {
            CallEndReason.USER_HANGUP: StageEndReason.USER_REQUESTED,
            CallEndReason.DECLINED: StageEndReason.AGENT_REQUESTED,
            CallEndReason.AGENT_HANGUP: StageEndReason.AGENT_REQUESTED,
            CallEndReason.RECOVERY_TIMEOUT: StageEndReason.IDLE_TIMEOUT,
            CallEndReason.TIME_LIMIT: StageEndReason.TIME_LIMIT,
            CallEndReason.SETUP_TIMEOUT: StageEndReason.INITIALIZATION_FAILED,
        }.get(reason, StageEndReason.SYSTEM_FAILURE)
        if reason is CallEndReason.PROVIDER_FAILED and not self._lifecycle.snapshot.has_connected:
            generic = StageEndReason.INITIALIZATION_FAILED
        self.begin_termination(generic)

    async def _terminate_call(self, reason):
        self._request_call_end(reason)
        return await asyncio.shield(self._lifetime.termination)

    def begin_termination(self, reason: StageEndReason) -> None:
        if not isinstance(reason, StageEndReason):
            raise TypeError("reason must be StageEndReason")
        if self._lifetime.termination is not None:
            return
        if self._termination_reason is None:
            self._termination_reason = {
                StageEndReason.USER_REQUESTED: CallEndReason.USER_HANGUP,
                StageEndReason.AGENT_REQUESTED: CallEndReason.DECLINED,
                StageEndReason.IDLE_TIMEOUT: CallEndReason.RECOVERY_TIMEOUT,
                StageEndReason.TIME_LIMIT: CallEndReason.TIME_LIMIT,
            }.get(reason, CallEndReason.SYSTEM_FAILURE)
        self._time_limit_changed.set()
        # 同步关闭输入与输出许可；终态和持久化不依赖挂断输入锁。
        self._interrupt()
        closed_at = self._monotonic()
        for seq, turn in self._turns.items():
            if (
                turn.speech_ended_at is not None
                or turn.recognized_at is not None
                or (seq, "generation") in self._latency_v2_seen
            ):
                self._record_latency_v2(seq, "terminal", closed_at, closed_at, status="incomplete")
        failed = not self._lifecycle.snapshot.has_connected and self._termination_reason in {
            CallEndReason.SYSTEM_FAILURE,
            CallEndReason.SETUP_TIMEOUT,
            CallEndReason.PROVIDER_FAILED,
        }
        outcome = (
            None
            if failed
            else (
                CallOutcome.CONNECTED
                if self._lifecycle.snapshot.has_connected
                else (
                    CallOutcome.DECLINED
                    if self._termination_reason is CallEndReason.DECLINED
                    else CallOutcome.CANCELLED_BEFORE_ANSWER
                )
            )
        )
        self._terminal = CallTerminated(
            self.call_id,
            self.client_request_id,
            "FAILED" if failed else "ENDED",
            outcome,
            self._termination_reason,
            self._active_duration_ms(self._now()),
            self._now(),
        )
        self._lifetime.begin(reason, self._terminate_owned)

    async def terminate(self, reason: StageEndReason) -> StageTerminationResult:
        self.begin_termination(reason)
        return await asyncio.shield(self._lifetime.termination)

    async def _terminate_owned(self) -> StageTerminationResult:
        with stage_timing(self.interaction_id, "stage.termination.total", stage_kind="call") as timing:
            result = await self._terminate_measured()
            timing.update(
                status="error" if result.finalization_error or result.cleanup_error else "success",
                finalization_error=result.finalization_error,
                cleanup_error=result.cleanup_error,
                resources_released=result.resources_released,
            )
            return result

    async def _terminate_measured(self) -> StageTerminationResult:
        error = None
        # _interrupt 已阻断旧输出；先交付 playback.stop，再发布唯一业务终态。
        stops = [t for t in self._tasks if t.get_name() == "call-playback-stop" and not t.done()]
        with stage_timing(self.interaction_id, "stage.termination.stop_tasks", stage_kind="call", phase="playback"):
            if stops:
                await asyncio.gather(*stops, return_exceptions=True)
        self._lifetime.interaction_ended = True
        await self._send_terminal_best_effort(self._terminal)
        try:
            with stage_timing(
                self.interaction_id, "stage.termination.stop_tasks", stage_kind="call", phase="initialization"
            ):
                await self._lifetime.stop_initialization()
            async with self._lifecycle_lock:
                if self._terminal.kind == "FAILED":
                    await self._transition(CallState.FAILED, end_reason=self._terminal.end_reason, publish=False)
                else:
                    if self._terminal.outcome is CallOutcome.DECLINED:
                        await self._transition(
                            CallState.DECLINED,
                            outcome=CallOutcome.DECLINED,
                            end_reason=self._terminal.end_reason,
                            publish=False,
                        )
                    else:
                        await self._transition(CallState.ENDING, publish=False)
                    await self._finish(self._terminal.outcome, self._terminal.end_reason)
        except Exception as failure:
            get_logger(__name__).exception("Call finalization failed call=%s", self.call_id)
            error = type(failure).__name__
        finally:
            await complete_owned(self._cleanup())
        return StageTerminationResult(
            interaction_id=self.interaction_id,
            reason=self._lifetime.reason,
            finalization_error=error or self._finalization_error,
            cleanup_error=type(self._resource_error).__name__ if self._resource_error else None,
            resources_released=self._resource_error is None,
        )

    async def _consume_events(self) -> None:
        assert self._provider is not None
        try:
            async for event in self._provider.events():
                if self.termination_requested:
                    return
                await self._on_omni_event(event)
            if not self.termination_requested:
                raise RuntimeError("omni session closed unexpectedly")
        except asyncio.CancelledError:
            raise
        except Exception:
            get_logger(__name__).exception("实时通话会话失败 call=%s", self.call_id)
            await self._terminate_call(CallEndReason.PROVIDER_FAILED)

    def _turn_for_item(self, item_id: str) -> int:
        if item_id not in self._item_turns:
            seq = len(self._turns) + 1
            self._item_turns[item_id] = seq
            self._turns[seq] = _Turn(
                "",
                first_audio_disqualified=self.state is CallState.RECONNECTING,
                started_at=self._monotonic(),
                started_at_timestamp=self._now().astimezone(timezone.utc).isoformat(timespec="milliseconds"),
            )
        return self._item_turns[item_id]

    def _record_endpointing(self, turn_seq, estimated_end_ns):
        if estimated_end_ns is not None:
            self._record_latency_v2(turn_seq, "endpointing", estimated_end_ns / 1e9)

    async def _on_omni_event(self, event):
        if self.termination_requested:
            return
        if isinstance(event, SpeechStarted):
            if event.item_id not in self._completed_items:
                self._awaiting_transcript.add(event.item_id)
            seq = self._turn_for_item(event.item_id)
            call_latency("input.speech_started", self.call_id, turn_seq=seq, item_id=event.item_id)
            self._active_speech_item_id = event.item_id
            self._user_speaking = True
            self._playback.set_user_speaking(True)
            self._interrupt(event.item_id)
            await self._cancel_model_replies()
        elif isinstance(event, SpeechStopped):
            seq = self._turn_for_item(event.item_id)
            stopped_at = self._monotonic()
            self._turns[seq].speech_ended_at = stopped_at
            self._record_latency_v2(seq, "started", stopped_at, stopped_at)
            self._record_endpointing(seq, event.estimated_end_ns)
            self._turns[seq].speech_ended_timestamp = (
                self._now().astimezone(timezone.utc).isoformat(timespec="milliseconds")
            )
            call_latency(
                "input.provider_speech_stopped",
                self.call_id,
                turn_seq=seq,
                item_id=event.item_id,
                estimated_end_ns=event.estimated_end_ns,
                estimate_method="pcm_rms_200_10ms",
            )
            self._release_user_speaking(event.item_id)
        elif isinstance(event, TranscriptFinal):
            self._accept_transcript(event)
        elif isinstance(event, ReplyStarted):
            seq = self._turn_for_item(event.item_id) if event.item_id is not None else None
            self._model_replies[event.response_id] = (seq, len(self._turns))
            self._generating.add(event.response_id)
            self._model_started_at[event.response_id] = self._monotonic()
            call_latency(
                "reply.generation_started",
                self.call_id,
                turn_seq=seq,
                response_id=event.response_id,
                item_id=event.item_id,
            )
            self._proactive_timer.stop_timer()
            self._proactive_reply_ready = False
        elif isinstance(event, ReplyFinished):
            call_latency("reply.generation_finished", self.call_id, response_id=event.response_id)
            self._generating.discard(event.response_id)
            self._refresh_proactive_timer()
            self._schedule_output()
        elif isinstance(event, ReplySegment):
            await self._accept_segment(event)
        elif isinstance(event, MemoryLookupRequested):
            self._request_memory(event)

    def _release_user_speaking(self, item_id, *, invalid=False):
        if item_id != self._active_speech_item_id:
            return
        self._user_speaking = False
        if invalid:
            self._playback.finish_invalid_user_speech()
        else:
            self._playback.set_user_speaking(False)
        self._refresh_proactive_timer()

    def _accept_transcript(self, event):
        self._awaiting_transcript.discard(event.item_id)
        if not event.text.strip():
            if (seq := self._item_turns.get(event.item_id)) is not None:
                self._proactive_empty_turns.add(seq)
            self._restore_proactive_reply()
            self._release_user_speaking(event.item_id, invalid=True)
            self._schedule_output()
            return
        if event.item_id in self._completed_items:
            return
        self._completed_items.add(event.item_id)
        self._proactive_timer.get_user_stimulus()
        self._proactive_reply_failed = False
        seq = self._turn_for_item(event.item_id)
        self._restore_proactive_reply()
        turn = self._turns[seq]
        turn.semantic = event.text
        turn.recognized_at = self._monotonic()
        call_latency(
            "turn.final", self.call_id, turn_seq=seq, item_id=event.item_id, measurement="final_transcript_received"
        )
        self._own_fact(
            self._write_fact(
                d.CallTurnCompleted(
                    **self._stimulus_fields(),
                    call_id=self._record.call_id,
                    turn_seq=seq,
                    audio_content=CallAudioSemantic(transcript=event.text),
                )
            )
        )

    async def _accept_segment(self, event):
        key = (event.response_id, event.segment_index)
        if event.response_id in self._cancelled_replies or key in self._segment_keys:
            return
        seq, _ = self._model_replies[event.response_id]
        self._record_latency_v2(seq, "generation", self._model_started_at[event.response_id])
        call_latency(
            "reply.segment_ready",
            self.call_id,
            turn_seq=seq,
            response_id=event.response_id,
            segment_index=event.segment_index,
        )
        self._segment_keys.add(key)
        self._segment_models[event.delivery_id] = key
        await self._submit_stimulus(
            d.CallReplySegmentReady(
                **self._stimulus_fields(),
                call_id=self._record.call_id,
                response_id=event.response_id,
                segment_index=event.segment_index,
                turn_seq=seq,
                text=event.text,
                tone=event.tone,
            ),
            turn_seq=seq,
        )

    def _request_memory(self, event):
        if event.response_id in self._cancelled_replies or event.tool_call_id in self._tool_calls:
            return
        call_latency(
            "retrieval.tool_requested",
            self.call_id,
            response_id=event.response_id,
            tool_call_id=event.tool_call_id,
            turn_seq=self._model_replies[event.response_id][0],
        )
        self._tool_calls[event.tool_call_id] = event.response_id
        self._spawn_handle(
            self._submit_stimulus(
                d.CallMemoryLookupRequested(
                    **self._stimulus_fields(),
                    call_id=self._record.call_id,
                    response_id=event.response_id,
                    tool_call_id=event.tool_call_id,
                    query=event.query,
                    turn_seq=self._model_replies[event.response_id][0],
                )
            ),
            name="call-memory-lookup",
        )

    async def _complete_memory_lookup(self, response_id, tool_call_id, result):
        owner = self._tool_calls.get(tool_call_id)
        if (
            owner == response_id
            and owner not in self._cancelled_replies
            and tool_call_id not in self._tool_results
            and not self.termination_requested
        ):
            self._tool_results.add(tool_call_id)
            call_latency(
                "retrieval.tool_completed",
                self.call_id,
                response_id=response_id,
                tool_call_id=tool_call_id,
                hit_count=len(result.hits),
                error=result.error,
                turn_seq=self._model_replies[response_id][0],
            )
            await self._provider.submit_tool_result(tool_call_id, result)
            call_latency(
                "retrieval.tool_submitted",
                self.call_id,
                response_id=response_id,
                tool_call_id=tool_call_id,
                turn_seq=self._model_replies[response_id][0],
            )
            self._refresh_proactive_timer()

    async def _cancel_model_replies(self):
        # 本地许可和停播已经由 _interrupt 撤销；取消云端失败不影响停播。
        stops = [task for task in self._tasks if task.get_name() == "call-playback-stop"]
        if stops:
            await asyncio.gather(*stops)
        responses = set(self._model_replies) - self._cancelled_replies
        self._cancelled_replies.update(responses)
        self._generating.difference_update(responses)
        for response_id in responses:
            await self._provider.interrupt(response_id)

    def _own_fact(self, operation: Awaitable[None]) -> None:
        previous = self._fact_tail

        async def write():
            try:
                if previous is not None:
                    await asyncio.shield(asyncio.gather(previous, return_exceptions=True))
                await operation
            except Exception as error:
                self._fact_error = self._fact_error or error
                self._request_call_end(CallEndReason.SYSTEM_FAILURE)
                raise
            finally:
                self._schedule_output()

        task = asyncio.create_task(write(), name="call-input-fact")
        self._fact_tail = task
        self._fact_tasks.add(task)
        task.add_done_callback(self._fact_tasks.discard)
        task.add_done_callback(self._observe_task)

    async def _write_fact(self, stimulus: d.Stimulus) -> tuple[d.ActionPlan, ...]:
        request = d.HandleStimulusRequest(
            request_id=str(uuid4()),
            stimulus=stimulus,
            interaction=self._agent_snapshot(),
            cancellation=d.CancellationToken(),
        )
        sink = _EndingPlanSink()
        report = await self._agent.handle_stimulus(request, sink, context=self._context)
        if report.request_status is not d.HandlingRequestStatus.COMPLETED:
            self._request_call_end(CallEndReason.SYSTEM_FAILURE)
            raise RuntimeError("call fact could not be accepted")
        return tuple(sink.plans)

    def _schedule_output(self) -> None:
        if self._lifetime.termination is not None:
            return
        if self._output_schedule is None or self._output_schedule.done():
            self._output_schedule = self._track(asyncio.create_task(self._try_output(), name="call-output-schedule"))
            self._output_schedule.add_done_callback(self._observe_task)

    def _deadline_reached(self) -> bool:
        return (
            self._connected_monotonic is not None
            and self._monotonic() >= self._connected_monotonic + self._time_limit_seconds
        )

    def _output_available(self) -> bool:
        return not (
            self._lifetime.termination is not None
            or self.state is not CallState.ACTIVE
            or self._pending_end_reason is not None
            or self._user_speaking
            or self._generating
            or any(
                key not in self._tool_results and owner not in self._cancelled_replies
                for key, owner in self._tool_calls.items()
            )
            or any(not task.done() for task in self._fact_tasks | self._handle_tasks)
            or self._request_tokens
            or self._execution_tokens
            or self._plans
            or (self._realize_task is not None and not self._realize_task.done())
            or self._pcm_buffered_bytes
            or self._pending_send
            or any(not r.playback_completed and not r.failed for r in self._responses.values())
        )

    async def _try_output(self) -> None:
        # One no-await selection step reserves warning/reply before spawning work.
        await asyncio.sleep(0)
        if self.state is CallState.ACTIVE and self._deadline_reached():
            self._request_call_end(CallEndReason.TIME_LIMIT)
            return
        if not self._output_available():
            return
        if self._warning.state is WarningState.IN_FLIGHT:
            return
        if self._warning.state is WarningState.PENDING and not self._awaiting_transcript:
            request_id = str(uuid4())
            self._warning.begin(request_id)
            remaining = self._connected_monotonic + self._time_limit_seconds - self._monotonic()
            self._spawn_handle(
                self._submit_stimulus(
                    d.CallTimeLimitWarning(
                        **self._stimulus_fields(),
                        call_id=self._record.call_id,
                        remaining_ms=max(0, int(remaining * 1000)),
                    ),
                    request_id=request_id,
                ),
                name="call-time-limit-warning",
            )
            return

    async def _submit_stimulus(
        self,
        stimulus: d.Stimulus,
        turn_seq: int | None = None,
        request_id: str | None = None,
    ) -> None:
        if self.termination_requested or self.state in {
            CallState.ENDING,
            CallState.ENDED,
            CallState.FAILED,
            CallState.DECLINED,
        }:
            return
        token = d.CancellationToken()
        request_id = request_id or str(uuid4())
        self._request_tokens.add(token)
        self._request_turn[request_id] = turn_seq
        request = d.HandleStimulusRequest(
            request_id=request_id,
            stimulus=stimulus,
            interaction=self._agent_snapshot(),
            cancellation=token,
        )
        sink = _PlanSink(self, request_id, token, turn_seq)
        timing = self._new_reply_timing(request_id, turn_seq, stimulus)
        try:
            with reply_timing_scope(timing):
                report = await self._agent.handle_stimulus(request, sink, context=self._context)
            if request_id == self._warning.request_id:
                self._warning.report = report
            if (
                isinstance(stimulus, (d.CallReplySegmentReady, d.CallMemoryLookupRequested))
                and report.request_status is d.HandlingRequestStatus.FAILED
                and not token.is_cancelled
            ):
                if turn_seq is not None:
                    self._turns[turn_seq].status = CallReplyStatus.FAILED
                raise RuntimeError("实时通话刺激处理失败")
        except Exception:
            self._finish_reply_timing(request_id, "failed")
            if request_id == self._warning.request_id:
                self._warning.finish(success=False)
            raise
        finally:
            self._request_tokens.discard(token)
            self._refresh_proactive_timer()
            self._settle_warning()
            self._schedule_output()
            if turn_seq is not None and not sink.ids:
                self._finish_user_turn(turn_seq)

    def _new_reply_timing(self, request_id, turn_seq, stimulus):
        if not isinstance(stimulus, d.CallReplySegmentReady):
            return None
        turn = self._turns.get(turn_seq)
        timing = CallReplyTiming(
            call_id=self._record.call_id,
            request_id=request_id,
            turn_seq=turn_seq,
            recognized_at=turn.recognized_at if turn else None,
            speech_ended_at=turn.speech_ended_at if turn else None,
            speech_end_basis="provider_speech_stopped_received",
            generation_started_at=self._model_started_at[stimulus.response_id],
            v2_sink=lambda phase, start, end: self._record_latency_v2(turn_seq, phase, start, end),
            response_id=stimulus.response_id,
            segment_index=stimulus.segment_index,
            sink=getattr(self._call_metrics, "record_reply_span", None),
            clock=self._monotonic,
            wall_clock=self._now,
        )
        timing.mark("reply_generated")
        self._reply_timings[request_id] = timing
        return timing

    def _finish_reply_timing(self, request_id, outcome):
        timing = self._reply_timings.get(request_id)
        if timing is not None:
            timing.finish(outcome)

    def _interrupt_reply_timings(self):
        for timing in self._reply_timings.values():
            timing.finish("interrupted")

    def _playback_barriers(self, plan: d.ActionPlan) -> tuple[str, ...]:
        if all(isinstance(action, d.RequestCallSpeech) for action in plan.actions):
            return ()
        pending = (key for key, r in self._responses.items() if not r.playback_completed and not r.failed)
        if len(plan.actions) == 1 and isinstance(plan.actions[0], d.Say):
            current = self._segment_models.get(plan.actions[0].call_delivery.response_id)
            if current is not None:
                # 同一回复的前序短句由单一执行队列保证发送顺序，播放确认只用于结算。
                return tuple(key for key in pending if not self._is_earlier_segment(key, current))
        return tuple(pending)

    def _is_earlier_segment(self, delivery_id: str, current: tuple[str, int]) -> bool:
        previous = self._segment_models.get(delivery_id)
        return previous is not None and previous[0] == current[0] and previous[1] < current[1]

    def _enqueue_plan(self, plan: d.ActionPlan, token: d.CancellationToken, turn_seq: int | None) -> None:
        barriers = self._playback_barriers(plan)
        for action in plan.actions:
            if isinstance(action, d.Say) and action.call_delivery.response_id is not None:
                self._responses[action.call_delivery.response_id] = _Response(
                    turn_seq=turn_seq,
                    provisional=action.call_delivery.provisional,
                    generation=self._generation,
                    settled=asyncio.Event(),
                    request_id=plan.origin_request_id,
                )
        if any(isinstance(action, d.LookupCallMemory) for action in plan.actions):
            self._spawn_handle(self._realize_plan(plan, None), name="call-memory-action")
            return
        self._plans.append(_QueuedPlan(plan, token, turn_seq, barriers))
        if self._realize_task is None or self._realize_task.done():
            self._realize_task = self._track(asyncio.create_task(self._realize(), name="call-realize"))
            self._realize_task.add_done_callback(self._resume_queued_plans)

    def _resume_queued_plans(self, completed) -> None:
        self._schedule_output()
        self._refresh_proactive_timer()
        if (
            self._realize_task is completed
            and self._plans
            and self.state in {CallState.RINGING, CallState.ACTIVE, CallState.RECONNECTING}
        ):
            self._realize_task = self._track(asyncio.create_task(self._realize(), name="call-realize"))
            self._realize_task.add_done_callback(self._resume_queued_plans)

    async def _realize(self) -> None:
        while self._plans and self.state not in {CallState.ENDING, CallState.ENDED, CallState.FAILED}:
            queued = self._plans.popleft()
            if queued.token.is_cancelled:
                continue
            if queued.barriers and not await self._wait_response_barriers(queued.barriers, queued.token):
                continue
            # Maintenance must not reset an already settled reply's status.
            turn_seq = (
                None
                if all(isinstance(action, d.CognitiveMaintenance) for action in queued.plan.actions)
                else queued.turn_seq
            )
            await self._realize_plan(queued.plan, turn_seq)

    async def _realize_plan(
        self, plan: d.ActionPlan, turn_seq: int | None, *, retried: frozenset[str] = frozenset()
    ) -> None:
        answer = next((action for action in plan.actions if isinstance(action, d.AnswerCall)), None)
        if answer is not None:
            await self._apply_answer(answer)
        ending = next((action for action in plan.actions if isinstance(action, d.EndCall)), None)
        if ending is not None:
            self._pending_end_reason = ending.reason
        execution_token = d.CancellationToken()
        self._execution_tokens.add(execution_token)
        proactive_generation = self._generation
        set_busy_count = (
            self._playback.set_maintenance_count
            if all(isinstance(action, d.CognitiveMaintenance) for action in plan.actions)
            else self._playback.set_generation_count
        )
        set_busy_count(1)
        self._refresh_proactive_timer()
        response_ids = frozenset(
            action.call_delivery.response_id
            for action in plan.actions
            if isinstance(action, d.Say) and action.call_delivery.response_id is not None
        )
        context = d.ExecutionContext(
            execution_id=str(uuid4()),
            interaction_id=self._ownership.call_id,
            current_interaction_revision=self._revision,
            cancellation=execution_token,
            interaction_context=self._context,
            call_output_permit=_CallOutputPermit(self, response_ids, self._generation),
            call_maintenance_snapshot=self._maintenance_snapshot(),
        )
        if (
            turn_seq is not None
            and turn_seq in self._turns
            and any(isinstance(action, d.Say) and not action.call_delivery.provisional for action in plan.actions)
        ):
            self._turns[turn_seq].status = CallReplyStatus.NOT_STARTED
        try:
            with reply_timing_scope(self._reply_timings.get(plan.origin_request_id)):
                report = await self._agent.realize_action_plan(plan, context, _OutputSink(self, context, turn_seq))
            await self._handle_plan_result(plan, report, turn_seq, execution_token, retried, response_ids)
            await self._settle_proactive_plan(plan, report, turn_seq, execution_token, proactive_generation)
        except asyncio.CancelledError:
            if turn_seq is not None:
                self._turns[turn_seq].status = CallReplyStatus.INTERRUPTED
            raise
        except Exception:
            get_logger(__name__).exception("通话行动执行失败 call=%s", self.call_id)
            self._request_call_end(CallEndReason.SYSTEM_FAILURE)
            if turn_seq is not None:
                self._turns[turn_seq].status = CallReplyStatus.FAILED
        finally:
            self._execution_tokens.discard(execution_token)
            self._settle_warning()
            set_busy_count(0)
            if turn_seq is not None and not self._turn_has_unsettled_response(turn_seq):
                self._finish_user_turn(turn_seq)
            self._refresh_proactive_timer()
            self._finish_pending_end_if_ready()

    async def _send_proactive_actions(self, plan, report, token):
        if report.status is d.ExecutionStatus.COMPLETED and not token.is_cancelled:
            for action in plan.actions:
                if isinstance(action, d.RequestCallSpeech):
                    await self._provider.push(InstructionText(action.instruction, "silence"))

    def _restore_proactive_reply(self):
        latest = max(self._turns.keys() - self._proactive_empty_turns, default=0)
        self._proactive_reply_ready = latest in self._proactive_realized_turns
        self._refresh_proactive_timer()

    async def _settle_proactive_plan(self, plan, report, turn_seq, token, generation):
        await self._send_proactive_actions(plan, report, token)
        if report.status is not d.ExecutionStatus.COMPLETED:
            self._proactive_reply_failed = True
        if (
            report.status is d.ExecutionStatus.COMPLETED
            and generation == self._generation
            and any(isinstance(action, d.Say) for action in plan.actions)
        ):
            self._proactive_reply_ready = True
            self._proactive_realized_turns.add(turn_seq if turn_seq is not None else 0)

    async def _handle_plan_result(self, plan, report, turn_seq, token, retried, response_ids):
        if any(isinstance(action, d.LookupCallMemory) for action in plan.actions):
            await self._handle_memory_results(plan, report, token)
            return
        if report.status is d.ExecutionStatus.FAILED and not token.is_cancelled:
            for response_id in response_ids:
                self._invalidate_latency(response_id, "action_failed")
            retry = self._retry_say_plan(plan, report, turn_seq, retried)
            if retry is not None:
                await self._realize_plan(retry, turn_seq, retried=retried | {retry.actions[0].action_id})
                return
            if any(isinstance(action, d.Say) for action in plan.actions):
                await self._transport_send(self._emit(CallReplyFailed(self._ownership.call_id)))
                if plan.origin_request_id != self._warning.request_id:
                    self._record_reply_failure(plan.origin_request_id)
                self._retire_unrealized_responses(response_ids)
            if turn_seq is not None:
                self._turns[turn_seq].status = CallReplyStatus.FAILED

    async def _handle_memory_results(self, plan, report, token):
        if token.is_cancelled:
            return
        results = {result.action_id: result for result in report.action_results}
        for action in plan.actions:
            if not isinstance(action, d.LookupCallMemory):
                continue
            result = results[action.action_id]
            if result.status in {d.ActionExecutionStatus.COMPLETED, d.ActionExecutionStatus.ALREADY_COMPLETED}:
                value = result.value
                if not isinstance(value, MemoryLookupResult):
                    raise TypeError("记忆查询行动没有返回 MemoryLookupResult")
            elif result.status is d.ActionExecutionStatus.FAILED:
                get_logger(__name__).warning("通话记忆工具执行失败 call=%s，解除本次等待", self.call_id)
                value = MemoryLookupResult((), "lookup_failed")
            else:
                continue
            await self._complete_memory_lookup(action.response_id, action.tool_call_id, value)

    def _record_reply_failure(self, request_id: str) -> None:
        if request_id in self._reply_timings:
            self._reply_timings[request_id].finish("failed")
        if request_id in self._failed_reply_requests:
            return
        self._failed_reply_requests.add(request_id)
        self._reply_failures += 1
        if self._reply_failures >= 2:
            task = self._track(
                asyncio.create_task(self._terminate_call(CallEndReason.SYSTEM_FAILURE), name="call-reply-failed")
            )
            task.add_done_callback(self._observe_task)

    def _invalidate_latency(self, response_id, reason):
        if response_id in self._latency_invalidated:
            return
        self._latency_invalidated.add(response_id)
        response = self._responses.get(response_id)
        call_latency(
            "reply.invalidated",
            self.call_id,
            response_id=response_id,
            reason=reason,
            turn_seq=response.turn_seq if response is not None else None,
        )
        timing = self._reply_timings.get(response.request_id) if response is not None else None
        if timing is not None:
            timing.invalidate(response_id, reason)

    def _record_response_latency(self, response_id, turn_seq, request_id):
        model_id, index = self._segment_models.get(response_id, (None, None))
        call_latency(
            "reply.response",
            self.call_id,
            turn_seq=turn_seq,
            request_id=request_id,
            response_id=response_id,
            model_response_id=model_id,
            segment_index=index,
        )

    def _retire_unrealized_responses(self, response_ids) -> None:
        for response_id in response_ids:
            response = self._responses[response_id]
            if response.stream_id is None and not response.message_completed:
                response.failed = True
                self._tombstones.add(response_id)
                response.settled.set()

    def _retry_say_plan(self, plan, report, turn_seq, retried):
        failed = next(
            (result for result in report.action_results if result.status is d.ActionExecutionStatus.FAILED), None
        )
        if (
            failed is None
            or failed.action_id in retried
            or failed.error_code
            not in {
                d.ExecutionErrorCode.AUDIO_EMPTY,
                d.ExecutionErrorCode.AUDIO_GENERATION_FAILED,
                d.ExecutionErrorCode.PROVIDER_TIMEOUT,
            }
        ):
            return None
        index = next(i for i, action in enumerate(plan.actions) if action.action_id == failed.action_id)
        action = plan.actions[index]
        if not isinstance(action, d.Say) or action.prepared_audio_ref is not None:
            return None
        old_id = action.call_delivery.response_id
        old = self._responses[old_id]
        new_id = f"{old_id}-retry"
        if old_id in self._segment_models:
            self._segment_models[new_id] = self._segment_models[old_id]
        self._record_response_latency(new_id, turn_seq, plan.origin_request_id)
        retry = replace(
            action,
            action_id=action.action_id,
            call_delivery=replace(action.call_delivery, response_id=new_id),
        )
        replacement = _Response(
            turn_seq=turn_seq,
            provisional=old.provisional,
            generation=self._generation,
            settled=asyncio.Event(),
            request_id=old.request_id,
        )
        # Preserve utterance ordering while retaining the failed response's tombstone.
        self._responses = {
            new_id if key == old_id else key: replacement if key == old_id else value
            for key, value in self._responses.items()
        }
        self._plans = deque(
            replace(queued, barriers=tuple(new_id if item == old_id else item for item in queued.barriers))
            for queued in self._plans
        )
        old.turn_seq = None
        old.request_id = None
        old.formal_text = None
        self._responses[old_id] = old
        return replace(plan, plan_id=f"{plan.plan_id}-retry", actions=(retry, *plan.actions[index + 1 :]))

    @staticmethod
    def _final_turn(seq: int, turn: _Turn) -> CallFinalTurn:
        text = turn.confirmed_text if turn.status in {CallReplyStatus.COMPLETED, CallReplyStatus.INTERRUPTED} else None
        return CallFinalTurn(seq, turn.semantic, turn.status, text, turn.reply_turn_seq, turn.confirmed_text)

    def _maintenance_snapshot(self) -> CallMaintenanceSnapshot:
        turns = []
        if any(not task.done() for task in self._fact_tasks):
            return CallMaintenanceSnapshot(self._record.call_id, ())
        for seq, turn in sorted(self._turns.items()):
            if not turn.semantic or seq in self._unfinished_turns or self._turn_has_unsettled_response(seq):
                break
            turns.append(self._final_turn(seq, turn))
        return CallMaintenanceSnapshot(self._record.call_id, tuple(turns))

    async def _apply_answer(self, action: d.AnswerCall) -> None:
        if self.termination_requested or action.call_id != self._record.call_id or self.state is not CallState.RINGING:
            return
        if action.decision.value == "decline":
            self._request_call_end(CallEndReason.DECLINED)
            return
        if not self._connection_available:
            self._pending_answer = action
            return
        connected_at = self._now()
        await self._transition_or_close(CallState.ACTIVE, ledger_facts={"connected_at": connected_at})
        if self.termination_requested:
            return
        self._connected_monotonic = self._monotonic()
        self._time_limit_task = self._track(asyncio.create_task(self._run_time_limit(), name="call-time-limit"))
        if not self._started:
            return
        await self._provider.push(InstructionText("opening", "opening"))

    async def _drain_pcm(self) -> None:
        while True:
            frame = await self._pcm.get()
            try:
                if self.state in {CallState.ACTIVE, CallState.RECONNECTING} and self._provider is not None:
                    try:
                        await self._provider.push(frame)
                    except Exception:
                        get_logger(__name__).exception("实时模型音频写入失败 call=%s", self.call_id)
                        await self._terminate_call(CallEndReason.PROVIDER_FAILED)
                        return
            finally:
                self._pcm_buffered_bytes = max(0, self._pcm_buffered_bytes - len(frame.payload))
                self._pcm.task_done()
                self._pcm_capacity_changed.set()
                self._schedule_output()

    def _report_retention(self, deadline):
        if self._retention_changed is not None:
            self._retention_changed(self, deadline, self._connection_generation)

    async def connection_changed(self, available: bool, generation: int) -> bool:
        if self.termination_requested or generation < self._connection_generation:
            return False
        if not available and generation != self._connection_generation:
            return False
        if available and not self.can_attach():
            return False
        self._connection_generation = generation
        if available:
            self._connection_available = True
            if self.state is CallState.ACTIVE:
                return True
            return await self.reconnect()
        await self.set_connection_available(False)
        return True

    async def expire_retention(self, deadline: float, generation: int) -> None:
        if (
            generation == self._connection_generation
            and self.state is CallState.RECONNECTING
            and self._recovery_deadline == deadline
            and self._monotonic() >= deadline
        ):
            self._request_call_end(CallEndReason.RECOVERY_TIMEOUT)

    def _refresh_proactive_timer(self) -> None:
        if (
            self.state is not CallState.ACTIVE
            or not self._connection_available
            or self._playback.silence_started_at is None
        ):
            self._proactive_reply_ready |= self._proactive_timer.running
            self._proactive_timer.stop_timer()
            return
        if (
            self._proactive_reply_ready
            and not self._proactive_reply_failed
            and not self._generating
            and not self._execution_tokens
            and not self._plans
            and not self._request_tokens
            and not self._user_speaking
            and not self._awaiting_transcript
            and not any(
                k not in self._tool_results and v not in self._cancelled_replies for k, v in self._tool_calls.items()
            )
        ):
            self._proactive_reply_ready = False
            self._proactive_timer.start_timer()

    def _on_speech_due(self, stimulus: d.ProactiveSpeechDue) -> None:
        self._spawn_handle(self._submit_proactive(stimulus), name="call-proactive")

    async def _submit_proactive(self, stimulus: d.ProactiveSpeechDue) -> None:
        if (
            self._proactive_timer.is_current(stimulus)
            and self._playback.silence_started_at is not None
            and self.state is CallState.ACTIVE
            and self._connection_available
            and not self._generating
            and not self._user_speaking
            and not self._deadline_reached()
            and self._warning.state not in {WarningState.PENDING, WarningState.IN_FLIGHT}
        ):
            await self._submit_stimulus(stimulus)

    async def _run_time_limit(self) -> None:
        assert self._connected_monotonic is not None
        deadline = self._connected_monotonic + self._time_limit_seconds
        if self._time_limit_warning_seconds > 0:
            await self._wait_until_monotonic(deadline - self._time_limit_warning_seconds)
            self._warning.due()
            self._schedule_output()
        await self._wait_until_monotonic(deadline)
        if await self._await_time_limit_active():
            self._request_call_end(CallEndReason.TIME_LIMIT)

    async def _await_time_limit_active(self) -> bool:
        # Preserve the original three-second recovery opportunity. Successful
        # resume retains the absolute deadline; failed recovery owns its reason.
        while self._termination_reason is None:
            if self.state is CallState.ACTIVE:
                return True
            if self.state is not CallState.RECONNECTING:
                return False
            self._time_limit_changed.clear()
            await self._time_limit_changed.wait()
        return False

    async def _wait_until_monotonic(self, deadline: float) -> None:
        while self._monotonic() < deadline:
            self._time_limit_changed.clear()
            remaining = deadline - self._monotonic()
            try:
                await asyncio.wait_for(self._time_limit_changed.wait(), timeout=remaining)
            except asyncio.TimeoutError:
                pass

    async def _transition(
        self,
        state: CallState,
        *,
        outcome: CallOutcome | None = None,
        end_reason: CallEndReason | None = None,
        ledger_facts: dict[str, object] | None = None,
        publish: bool = True,
    ) -> None:
        async with self._transition_lock:
            if self.termination_requested and state in {CallState.RINGING, CallState.ACTIVE, CallState.RECONNECTING}:
                return
            lifecycle = CallLifecycle()
            lifecycle._snapshot = self._lifecycle.snapshot
            snapshot = lifecycle.transition(state, outcome=outcome, end_reason=end_reason)
            # 墙钟可能在相邻状态更新间不变，账本版本仍必须严格递增。
            wall_now = self._now()
            updated_at = max(wall_now, self._record.updated_at + timedelta(microseconds=1))
            changes: dict[str, object] = {"state": state, "updated_at": updated_at}
            if outcome is not None:
                changes["outcome"] = outcome
            if end_reason is not None:
                changes["end_reason"] = end_reason
            if ledger_facts:
                changes.update(ledger_facts)
            if state is CallState.ENDED:
                changes["ended_at"] = wall_now
            updated = self._record.with_update(**changes)
            expected_state = self._record.state
            # 本进程先提交交互事实，持久化失败单独报告；挂断不会与在途 ACTIVE 得出矛盾终态。
            self._lifecycle._snapshot = snapshot
            self._playback.set_call_state(snapshot.state)
            self._record = updated
            changed = await complete_owned(
                asyncio.to_thread(
                    self._repository.update_if_state,
                    self._record.call_id,
                    expected_state=expected_state,
                    record=updated,
                )
            )
        if not changed:
            persisted = await complete_owned(asyncio.to_thread(self._repository.find_by_id, self._record.call_id))
            if persisted is None or self._record_identity(persisted) != self._record_identity(self._record):
                raise RuntimeError("call ledger identity changed during CAS failure")
            raise RuntimeError("call ledger CAS failed")
        self._record_metric(
            CallMetricName.STATE,
            duration_ms=0,
            labels={"state": state.value, "result": CallMetricResult.SUCCEEDED.value},
        )
        if publish:
            await self._publish_state(snapshot)

    async def _publish_state(self, snapshot) -> None:
        try:
            await self._emit(
                CallStateChanged(
                    self._ownership.call_id,
                    snapshot.state,
                    self._ownership.client_request_id,
                    self._record.connected_at,
                )
            )
        except BaseException as error:
            if isinstance(error, Exception) and snapshot.state in {
                CallState.ENDING,
                CallState.DECLINED,
                CallState.ENDED,
            }:
                get_logger(__name__).warning("Call terminal state delivery failed state=%s", snapshot.state.value)
                return
            if snapshot.has_connected and self._final is None:
                self._request_transport_abort()
            raise

    async def _transition_or_close(self, state: CallState, **facts: object) -> None:
        await self._transition(state, **facts)

    async def _finish(self, outcome: CallOutcome, reason: CallEndReason) -> CallFinalSnapshot:  # noqa: C901
        try:
            with stage_timing(
                self.interaction_id, "stage.termination.stop_tasks", stage_kind="call", phase="inflight"
            ) as timing:
                try:
                    await self._drain_facts()
                except Exception:
                    # The accepted input ledger still supplies ending facts. Report
                    # the write failure after settlement instead of skipping it.
                    timing["status"] = "error"
                    get_logger(__name__).warning("Call fact write failed before ending call=%s", self.call_id)
                # Admission is already closed (ENDING/DECLINED). Drain any owned
                # maintenance write before freezing the final progress boundary.
                if self._realize_task is not None and self._realize_task is not asyncio.current_task():
                    await asyncio.gather(self._realize_task, return_exceptions=True)
            ended = self._terminal.ended_at
            duration = self._terminal.active_duration_ms
            terminal_facts = {"ended_at": ended, "active_duration_ms": duration}
            if self.state is CallState.DECLINED:
                await self._transition(
                    CallState.ENDED, outcome=outcome, end_reason=reason, ledger_facts=terminal_facts, publish=False
                )
            elif self.state is CallState.ENDING:
                await self._transition(
                    CallState.ENDED, outcome=outcome, end_reason=reason, ledger_facts=terminal_facts, publish=False
                )
            terminal = CallTerminalFacts(self._record.call_id, outcome, reason, duration, ended)
            completed = tuple(self._final_turn(seq, turn) for seq, turn in sorted(self._turns.items()) if turn.semantic)
            persisted = await complete_owned(asyncio.to_thread(self._repository.find_by_id, self._record.call_id))
            progress = persisted.maintenance_turn_seq if persisted is not None else self._record.maintenance_turn_seq
            if self._context is not None:
                progress = self._context.conversation.read_call_maintenance_progress()
            segments = tuple(
                CallConfirmedSegment(
                    response_id=model_id,
                    segment_index=index,
                    turn_seq=self._model_replies[model_id][0],
                    anchor_turn_seq=self._model_replies[model_id][1],
                    text=response.formal_text,
                )
                for delivery_id, (model_id, index) in self._segment_models.items()
                if (response := self._responses.get(delivery_id)) is not None and response.confirmed
            )
            self._final = CallFinalSnapshot(terminal, completed, progress, segments)
        except BaseException:
            await complete_owned(self._cleanup())
            raise
        cleanup_error = await complete_owned(self._cleanup(close_context=False))
        try:
            result = await self._complete_ending(self._final) if self._context is not None else None
            if self._save_history is not None:
                await complete_owned(self._save_history(self._final, result=result))
            if cleanup_error is not None:
                raise cleanup_error
        finally:
            resource_error = await self._close_resources()
            self._resource_error = self._resource_error or resource_error
        return self._final

    async def _complete_ending(self, snapshot) -> CallEndingResult | None:
        """Deliver the sole settlement stimulus using this call's original context."""
        try:
            token = d.CancellationToken()
            request = d.HandleStimulusRequest(
                request_id=str(uuid4()),
                stimulus=d.CallEnding(
                    **self._stimulus_fields(),
                    call_id=self._record.call_id,
                    reason=snapshot.terminal.end_reason,
                    final_snapshot=snapshot,
                ),
                interaction=self._agent_snapshot(),
                cancellation=token,
            )
            sink = _EndingPlanSink()
            report = await self._agent.handle_stimulus(request, sink, context=self._context)
            if report.request_status is not d.HandlingRequestStatus.COMPLETED:
                raise RuntimeError("Agent failed to handle CallEnding")
            if snapshot.terminal.outcome is not CallOutcome.CONNECTED:
                if sink.plans:
                    raise RuntimeError("nonconnected CallEnding must not run cognition")
                return None
            if (
                len(sink.plans) != 1
                or len(sink.plans[0].actions) != 1
                or not isinstance(sink.plans[0].actions[0], d.FinalizeCall)
            ):
                raise RuntimeError("CallEnding must produce exactly one FinalizeCall")
            execution = d.ExecutionContext(
                execution_id=str(uuid4()),
                interaction_id=self.call_id,
                current_interaction_revision=self._revision,
                cancellation=token,
                interaction_context=self._context,
            )
            realized = await self._agent.realize_action_plan(sink.plans[0], execution, _EndingOutputSink())
            if realized.status is not d.ExecutionStatus.COMPLETED or len(realized.action_results) != 1:
                raise RuntimeError("FinalizeCall failed")
            result = realized.action_results[0].value
            if not isinstance(result, CallEndingResult):
                raise TypeError("FinalizeCall must return CallEndingResult")
            return result
        except Exception:
            self._finalization_error = "call ending maintenance failed"
            get_logger(__name__).exception("CallEnding failed call=%s", self.call_id)
            if snapshot.terminal.outcome is not CallOutcome.CONNECTED:
                return None
            working = self._context.conversation.read_working().summary.text if self._context is not None else ""
            progress = (
                self._context.conversation.read_call_maintenance_progress()
                if self._context is not None
                else snapshot.maintenance_turn_seq
            )
            summary, source = fallback_call_summary(working)
            return CallEndingResult(summary, source, False, progress)

    async def _emit(self, output: CallStageOutput) -> None:
        if self.termination_requested and not isinstance(output, (CallTerminated, CallPlaybackStop)):
            return
        await self._output_sink(self.call_id, output)

    @property
    def is_finalizing(self) -> bool:
        """实时退出已开始，不能接受新的交互接入。"""
        return self.termination_requested

    def can_attach(self) -> bool:
        """检查能否申请连接；实际接入仍须重验恢复期限和连接状态。"""
        return not self.termination_requested and (self.state is CallState.ACTIVE or self.can_reconnect())

    async def _send_terminal_best_effort(self, snapshot: CallTerminated) -> None:
        """Bound terminal delivery after realtime cleanup, before cognition.

        Cancellation cannot retract bytes already written by a transport, so the
        binding remains responsible for terminal idempotency.
        """
        task = asyncio.create_task(self._emit(snapshot), name="call-terminal-delivery")
        try:
            await asyncio.wait_for(task, timeout=self._terminal_delivery_timeout)
        except TimeoutError:
            if not task.done():
                task.cancel()
            await asyncio.gather(task, return_exceptions=True)
        except Exception as error:
            get_logger(__name__).warning(
                "Call terminal delivery failed call=%s type=%s", self.call_id, type(error).__name__
            )
            await asyncio.gather(task, return_exceptions=True)
        except asyncio.CancelledError:
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)
            raise

    def _interrupt(self, item_id=None) -> None:
        # Speech activity may end with an empty transcript. Preserve the completed
        # reply until valid input or a new model reply supersedes it.
        self._proactive_reply_ready = item_id is not None and (
            self._proactive_reply_ready or self._proactive_timer.running
        )
        self._proactive_timer.stop_timer()
        self._interrupt_reply_timings()
        self._record_metric(
            CallMetricName.INTERRUPT,
            duration_ms=0,
            numeric={"interrupt_count": 1},
            labels={"result": CallMetricResult.SUCCEEDED.value},
        )
        warning_responses = [
            r
            for r in self._responses.values()
            if self._warning.request_id is not None and r.request_id == self._warning.request_id and not r.provisional
        ]
        self._warning.interrupt(
            playback_succeeded=bool(warning_responses)
            and all(r.message_completed and r.playback_completed and not r.failed for r in warning_responses)
        )
        self._generation += 1
        for token in self._request_tokens:
            token.cancel(d.CancellationReason.SUPERSEDED)
        for token in self._execution_tokens:
            token.cancel(d.CancellationReason.SUPERSEDED)
        affected = [
            response_id
            for response_id, response in reversed(self._responses.items())
            if response_id == self._active_response_id or (not response.playback_completed and not response.failed)
        ]
        stops = []
        for affected_response in affected:
            call_latency("reply.interrupt", self.call_id, response_id=affected_response, item_id=item_id)
            self._invalidate_latency(affected_response, "interrupted")
            self._tombstones.add(affected_response)
            response = self._responses.get(affected_response)
            turn_seq = response.turn_seq if response is not None else None
            # 只播完前几句的轮次被打断，即使本次插话被判为空，也不能恢复该轮的主动发言。
            self._proactive_realized_turns.discard(turn_seq if turn_seq is not None else 0)
            if (
                turn_seq is not None
                and turn_seq in self._turns
                and self._turns[turn_seq].status is not CallReplyStatus.FAILED
            ):
                self._turns[turn_seq].status = CallReplyStatus.INTERRUPTED
            stream_ids = tuple(
                stream_id
                for response_id, stream_id in self._playback.pending_streams
                if response_id == affected_response
            )
            if response is not None:
                response.failed = True
                if not stream_ids and response.settled is not None:
                    response.settled.set()
            stops.append((affected_response, stream_ids))
        if stops:
            self._proactive_reply_ready = False
            task = self._track(asyncio.create_task(self._stop_responses(stops), name="call-playback-stop"))
            task.add_done_callback(self._observe_task)
        self._plans.clear()
        # Cancel reply work, but keep accepted inputs pending for the next batch.
        self._unfinished_turns.clear()
        self._playback.set_unfinished_user_turn_count(len(self._unfinished_turns))
        for task in tuple(self._handle_tasks):
            self._cancel_task(task)
        self._cancel_task(self._realize_task)

    async def _drain_facts(self) -> None:
        if self._fact_tail is not None:
            await asyncio.shield(self._fact_tail)
        if self._fact_error is not None:
            raise self._fact_error

    async def _cleanup(self, *, close_context: bool = True) -> BaseException | None:
        with stage_timing(
            self.interaction_id, "stage.termination.cleanup", stage_kind="call", close_context=close_context
        ) as timing:
            error = await self._cleanup_measured(close_context=close_context)
            if error is not None:
                timing.update(status="error", error_type=type(error).__name__)
            return error

    async def _cleanup_measured(self, *, close_context: bool) -> BaseException | None:
        if self._retention_changed is not None:
            self._report_retention(None)
        self._plans.clear()
        with stage_timing(self.interaction_id, "stage.termination.stop_tasks", stage_kind="call", phase="cleanup"):
            current = asyncio.current_task()
            pending = tuple(task for task in self._tasks if task is not current and not task.done())
            for task in pending:
                self._cancel_task(task)
            if pending:
                await asyncio.gather(*pending, return_exceptions=True)
        try:
            await self._drain_facts()
            cleanup_error = None
        except BaseException as error:
            cleanup_error = error
        resource_error = await self._close_resources(close_context=close_context)
        self._resource_error = self._resource_error or resource_error
        cleanup_error = cleanup_error or resource_error
        while not self._pcm.empty():
            try:
                frame = self._pcm.get_nowait()
                self._pcm_buffered_bytes = max(0, self._pcm_buffered_bytes - len(frame.payload))
                self._pcm.task_done()
            except asyncio.QueueEmpty:
                break
        self._playback.close()
        self._receipts.clear()
        self._turns.clear()
        self._unfinished_turns.clear()
        self._completed_items.clear()
        self._responses.clear()
        self._fact_tasks.clear()
        self._fact_tail = None
        self._fact_error = None
        return cleanup_error

    async def _close_resources(self, *, close_context: bool = True) -> BaseException | None:
        cleanup_error: BaseException | None = None
        if self._provider is not None:
            if self._provider_close_task is None:
                self._provider_close_task = asyncio.create_task(self._provider.close(), name="call-provider-close")
            try:
                await asyncio.shield(self._provider_close_task)
            except BaseException as error:
                cleanup_error = error
            else:
                self._provider = None
        if close_context and self._context is not None:
            try:
                await self._context.close()
            except BaseException as error:
                cleanup_error = cleanup_error or error
            finally:
                self._context = None
        return cleanup_error

    def _answer_requested(self) -> d.CallAnswerRequested:
        return d.CallAnswerRequested(
            **self._stimulus_fields(), call_id=self._record.call_id, requested_at=self._record.requested_at
        )

    def _agent_snapshot(self, *, pending=()) -> d.CallInteractionSnapshot:
        return d.CallInteractionSnapshot(
            interaction_id=self._ownership.call_id,
            interaction_revision=self._revision,
            user_id=self._record.user_id,
            pending_stimuli=pending,
            now=self._now(),
            timezone=ZoneInfo("Asia/Shanghai"),
            supported_outputs=frozenset(d.AgentOutputKind),
            call_id=self._record.call_id,
            state=self.state,
            connection_state=(
                d.ConnectionState.CONNECTED if self.state is CallState.ACTIVE else d.ConnectionState.DISCONNECTED
            ),
        )

    def _stimulus_fields(self) -> dict[str, object]:
        return {
            "stimulus_id": str(uuid4()),
            "schema_version": 1,
            "occurred_at": self._now(),
            "source": d.StimulusSource.STAGE,
            "target_character_ids": (self._record.character_id,),
            "user_id": self._record.user_id,
            "ephemeral": True,
        }

    def _own_provider(self, provider: OmniSession) -> None:
        # 此回调无 await、赋值后不抛；初始化退出前 termination 不会关闭资源。
        if provider is self._provider and self._provider is not None:
            return
        if self._provider is not None or self._provider_close_task is not None:
            raise RuntimeError("provider session was already registered")
        if provider is None or not callable(getattr(provider, "close", None)):
            raise TypeError("provider must supply a close operation")
        self._provider = provider

    def _remaining_setup_time(self) -> float:
        if self.termination_requested:
            raise asyncio.CancelledError
        remaining = self._ownership.setup_deadline - self._monotonic()
        if remaining <= 0:
            raise asyncio.TimeoutError("call setup deadline elapsed")
        return remaining

    def _require_setup_time(self) -> None:
        self._remaining_setup_time()

    async def _await_setup(
        self,
        awaitable: Awaitable[Any],
        *,
        cleanup: Callable[[Any], Awaitable[None]] | None = None,
    ) -> Any:
        remaining = self._ownership.setup_deadline - self._monotonic()
        if remaining <= 0:
            if inspect.iscoroutine(awaitable):
                awaitable.close()
            raise TimeoutError("call setup deadline elapsed")
        task = asyncio.create_task(awaitable)
        try:
            # 结束通话时，即使资源同时就绪，也必须处理初始化协程的取消请求。
            done, _ = await asyncio.wait({task}, timeout=remaining)
            if not done:
                raise asyncio.TimeoutError
            return task.result()
        except (asyncio.CancelledError, asyncio.TimeoutError) as error:
            task.cancel()
            await complete_owned(self._dispose_late_setup(task, cleanup))
            if isinstance(error, asyncio.TimeoutError):
                raise TimeoutError("call setup deadline elapsed") from None
            raise

    async def _dispose_late_setup(self, task, cleanup):
        value = (await asyncio.gather(task, return_exceptions=True))[0]
        if cleanup is not None and not isinstance(value, BaseException):
            try:
                await cleanup(value)
            except Exception as failure:
                self._resource_error = self._resource_error or failure
                get_logger(__name__).exception("Call late resource cleanup failed call=%s", self.call_id)

    def _setup_expired(self) -> bool:
        return self._monotonic() >= self._ownership.setup_deadline

    def _now(self) -> datetime:
        value = self._wall_clock()
        return value if value.tzinfo is not None else value.replace(tzinfo=timezone.utc)

    def _record_metric(
        self,
        name,
        *,
        duration_ms,
        status=CallMetricStatus.SUCCESS,
        numeric=None,
        labels=None,
        start_ts: str | None = None,
    ) -> None:
        if self._call_metrics is None:
            return
        end_timestamp = self._now().astimezone(timezone.utc).isoformat(timespec="milliseconds")
        try:
            self._call_metrics.record(
                CallMetric(
                    call_id=self._record.call_id,
                    name=name,
                    start_ts=start_ts or end_timestamp,
                    end_ts=end_timestamp,
                    duration_ms=duration_ms,
                    status=status,
                    numeric=numeric,
                    labels=labels,
                )
            )
        except Exception:
            pass

    def _active_duration_ms(self, ended: datetime) -> int:
        _ = ended
        if self._connected_monotonic is None:
            return 0
        stop = self._first_disconnect_monotonic or self._monotonic()
        return max(0, int((stop - self._connected_monotonic) * 1000))

    @staticmethod
    def _valid_pcm(receipt: CallIngressReceipt, payload: bytes) -> bool:
        return (
            isinstance(receipt, CallIngressReceipt)
            and bool(receipt.call_id)
            and receipt.direction == "client_to_server"
            and type(receipt.seq) is int
            and receipt.seq > 0
            and isinstance(receipt.fingerprint, bytes)
            and len(receipt.fingerprint) == 32
            and isinstance(payload, bytes)
            and bool(payload)
            and len(payload) % 2 == 0
        )

    async def _stop_responses(self, stops: list[tuple[str, tuple[int, ...]]]) -> None:
        # 先撤回队尾，避免停止当前句后客户端开始播放已预发的下一句。
        for response_id, stream_ids in stops:
            if stream_ids:
                await self._transport_send(self._emit(CallPlaybackStop(response_id, stream_ids)))
            else:
                self._settle_response_if_complete(response_id)

    async def _transport_send(self, operation: Awaitable[None]) -> None:
        try:
            await operation
        except asyncio.CancelledError:
            # Interruption and shutdown cancel owned output; neither is a wire failure.
            raise
        except Exception:
            if self._lifecycle.snapshot.has_connected and self._final is None:
                self._request_transport_abort()
            raise

    def _request_transport_abort(self) -> None:
        if self._aborting_transport or self._final is not None:
            return
        self._aborting_transport = True
        task = self._track(asyncio.create_task(self._abort_transport(), name="call-transport-abort"))
        self._transport_abort_task = task
        task.add_done_callback(self._observe_task)

    async def _abort_transport(self) -> None:
        try:
            await self._terminate_call(CallEndReason.SYSTEM_FAILURE)
        finally:
            self._aborting_transport = False

    @staticmethod
    def _observe_task(task: asyncio.Task[Any]) -> None:
        if task.cancelled():
            return
        task.exception()

    def _track(self, task: asyncio.Task[Any]) -> asyncio.Task[Any]:
        self._tasks.add(task)
        task.add_done_callback(self._tasks.discard)
        return task

    def _spawn_handle(self, awaitable: Awaitable[None], *, name: str) -> None:
        task = self._track(asyncio.create_task(awaitable, name=name))
        self._handle_tasks.add(task)
        task.add_done_callback(self._handle_tasks.discard)
        task.add_done_callback(self._handle_finished)
        task.add_done_callback(lambda _: self._schedule_output())

    def _handle_finished(self, task):
        if task.cancelled():
            return
        error = task.exception()
        if error is not None and not self.termination_requested:
            get_logger(__name__).error("通话工作失败 call=%s type=%s", self.call_id, type(error).__name__)
            failed = self._track(asyncio.create_task(self._terminate_call(CallEndReason.SYSTEM_FAILURE)))
            failed.add_done_callback(self._observe_task)

    def _finish_pending_end_if_ready(self) -> None:
        if (
            self._pending_end_reason is None
            or self._playback.pending_streams
            or self._execution_tokens
            or any(not response.playback_completed and not response.failed for response in self._responses.values())
        ):
            return
        reason = self._pending_end_reason
        self._pending_end_reason = None
        task = self._track(asyncio.create_task(self._terminate_call(reason), name="call-agent-end"))
        task.add_done_callback(self._observe_task)

    def _settle_response_if_complete(self, response_id: str) -> None:
        if any(item_response == response_id for item_response, _ in self._playback.pending_streams):
            return
        response = self._responses.get(response_id)
        if response is None:
            return
        response.playback_completed = True
        if response.settled is not None:
            response.settled.set()
        if (
            not response.provisional
            and not response.failed
            and response.message_completed
            and response.stream_id is not None
            and response.formal_text
            and not response.confirmation_started
        ):
            response.confirmation_started = True
            self._own_fact(self._confirm_response(response_id, response))
        if self._active_response_id == response_id:
            self._active_response_id = None
        self._schedule_output()

    async def _confirm_response(self, response_id: str, response: _Response) -> None:
        plans = await self._write_fact(
            d.CallReplyConfirmed(
                **self._stimulus_fields(),
                call_id=self._record.call_id,
                turn_seq=response.turn_seq,
                response_id=response_id,
                text=response.formal_text,
            )
        )
        response.confirmed = True
        if response.turn_seq is not None:
            turn = self._turns[response.turn_seq]
            turn.status = CallReplyStatus.COMPLETED
            turn.confirmed_text = "\n".join(
                item.formal_text
                for item in self._responses.values()
                if item.turn_seq == response.turn_seq and item.confirmed
            )
        if response.request_id != self._warning.request_id:
            self._reset_failures_after_playback(response)
        self._settle_warning()
        if self._lifetime.termination is None:
            for plan in plans:
                self._enqueue_plan(plan, d.CancellationToken(), None)
        self._refresh_proactive_timer()

    def _settle_warning(self) -> None:
        warning = self._warning
        if warning.state is not WarningState.IN_FLIGHT or warning.report is None or self._execution_tokens:
            return
        responses = [r for r in self._responses.values() if r.request_id == warning.request_id and not r.provisional]
        failed = warning.report.request_status is not d.HandlingRequestStatus.COMPLETED
        if (
            not failed
            and responses
            and not any(r.failed for r in responses)
            and not all(r.confirmed for r in responses)
        ):
            return
        success = not failed and bool(responses) and all(r.confirmed and not r.failed for r in responses)
        warning.finish(success=success)
        if not success:
            get_logger(__name__).warning("Call time-limit warning failed call={}", self.call_id)
        self._schedule_output()

    def _reset_failures_after_playback(self, response) -> None:
        if not response.provisional and response.request_id is not None:
            request_responses = [
                item
                for item in self._responses.values()
                if item.request_id == response.request_id and not item.provisional
            ]
            if all(
                item.playback_completed and item.message_completed and not item.failed for item in request_responses
            ):
                self._reply_failures = 0

    def _finish_user_turn(self, turn_seq: int) -> None:
        self._unfinished_turns.discard(turn_seq)
        self._playback.set_unfinished_user_turn_count(len(self._unfinished_turns))

    def _turn_has_unsettled_response(self, turn_seq: int) -> bool:
        return any(
            response.turn_seq == turn_seq and not response.playback_completed and not response.failed
            for response in self._responses.values()
        )

    async def _wait_response_barriers(self, response_ids: tuple[str, ...], token: d.CancellationToken) -> bool:
        for response_id in response_ids:
            response = self._responses.get(response_id)
            if response is None or response.settled is None:
                continue
            while not response.settled.is_set():
                if token.is_cancelled or response.generation != self._generation:
                    return False
                try:
                    await asyncio.wait_for(response.settled.wait(), timeout=0.05)
                except asyncio.TimeoutError:
                    continue
        return not token.is_cancelled

    @staticmethod
    def _record_identity(record: CallSessionRecord) -> tuple[object, ...]:
        return (
            record.call_id,
            record.client_request_id,
            record.user_id,
            record.character_id,
            record.requested_at,
            record.created_at,
        )

    @staticmethod
    def _cancel_task(task: asyncio.Task[Any] | None) -> None:
        if task is not None and not task.done() and task is not asyncio.current_task():
            task.cancel()


class _PlanSink:
    def __init__(self, stage: CallStage, request_id: str, token: d.CancellationToken, turn_seq: int | None) -> None:
        self._stage, self._request_id, self._token, self._turn_seq, self._ids = stage, request_id, token, turn_seq, []

    @property
    def ids(self) -> tuple[str, ...]:
        return tuple(self._ids)

    async def emit(self, plan: d.ActionPlan) -> d.PlanReceipt:
        if (
            self._token.is_cancelled
            or plan.origin_request_id != self._request_id
            or plan.interaction_id != self._stage._ownership.call_id
            or plan.plan_ordinal != len(self._ids)
        ):
            raise d.SinkRejectedError("stale or invalid call plan", code=d.SinkRejectionCode.IDENTITY_MISMATCH)
        self._ids.append(plan.plan_id)
        self._stage._enqueue_plan(plan, self._token, self._turn_seq)
        for action in plan.actions:
            if isinstance(action, d.Say) and action.call_delivery.response_id:
                self._stage._record_response_latency(action.call_delivery.response_id, self._turn_seq, self._request_id)

        timing = self._stage._reply_timings.get(self._request_id)
        if timing is not None and any(
            isinstance(action, d.Say) and not action.call_delivery.provisional for action in plan.actions
        ):
            timing.mark("reply_submitted")
        return d.PlanReceipt(plan_id=plan.plan_id, status=d.PlanAcceptanceStatus.ACCEPTED)


class _OutputSink:
    def __init__(self, stage: CallStage, context: d.ExecutionContext, turn_seq: int | None) -> None:
        self._stage, self._context, self._turn_seq = stage, context, turn_seq

    async def emit(self, output: d.AgentOutput) -> d.OutputReceipt:
        response_id = self._validate(output)
        self._capture_text(output)
        await self._deliver(output, response_id)
        return d.OutputReceipt(
            execution_id=output.execution_id, sequence_no=output.sequence_no, status=d.OutputAcceptanceStatus.ACCEPTED
        )

    def _validate(self, output: d.AgentOutput) -> str | None:
        if (
            self._stage.state in {CallState.ENDING, CallState.ENDED, CallState.FAILED, CallState.DECLINED}
            or output.execution_id != self._context.execution_id
            or self._context.cancellation.is_cancelled
        ):
            raise d.SinkRejectedError("stale call output", code=d.SinkRejectionCode.STALE_INTERACTION)
        response_id = output.call_delivery.response_id
        if response_id is not None and response_id in self._stage._tombstones:
            raise d.SinkRejectedError("response was interrupted", code=d.SinkRejectionCode.STALE_INTERACTION)
        if response_id is not None:
            self._stage._active_response_id = response_id
            response = self._stage._responses.get(response_id)
            if response is None or response.generation != self._stage._generation:
                raise d.SinkRejectedError("response permit is stale", code=d.SinkRejectionCode.STALE_INTERACTION)

        return response_id

    def _capture_text(self, output: d.AgentOutput) -> None:
        if not isinstance(output, d.TextFinalOutput) or output.call_delivery.provisional:
            return
        response = self._stage._responses[output.call_delivery.response_id]
        response.formal_text = output.text
        if self._turn_seq is not None:
            turn = self._stage._turns[self._turn_seq]
            turn.formal_text = output.text
            self._stage._record_metric(
                CallMetricName.FORMAL_REPLY,
                duration_ms=max(0, (self._stage._monotonic() - turn.started_at) * 1000),
                labels={"result": CallMetricResult.SUCCEEDED.value},
            )

    async def _deliver(self, output: d.AgentOutput, response_id: str | None) -> None:
        if isinstance(output, d.AudioChunkOutput):
            if output.framing is not d.AudioFraming.RAW_PCM or output.audio_format != d.CALL_PCM_FORMAT:
                raise d.SinkRejectedError(
                    "CALL audio must be canonical PCM", code=d.SinkRejectionCode.UNSUPPORTED_OUTPUT
                )
            assert response_id is not None
            await self._send_audio(response_id, output)
        elif isinstance(output, d.MessageEndOutput):
            if response_id is not None:
                response = self._stage._responses[response_id]
                response.message_completed = output.status is d.MessageEndStatus.COMPLETED
                if response.message_completed and response.playback_completed and response.stream_id is not None:
                    self._stage._settle_response_if_complete(response_id)
                if not response.message_completed:
                    self._stage._invalidate_latency(response_id, "output_failed")
                    self._stage._tombstones.add(response_id)
                    response.failed = True
                    stream_ids = (response.stream_id,) if response.stream_id is not None else ()
                    if stream_ids:
                        await self._stage._transport_send(self._stage._emit(CallPlaybackStop(response_id, stream_ids)))
                    elif response.settled is not None:
                        response.settled.set()
        elif isinstance(output, d.ExpressionOutput):
            await self._stage._transport_send(self._stage._emit(CallOutput(output)))

    async def _send_audio(self, response_id: str, output: d.AudioChunkOutput) -> None:
        response = self._stage._responses[response_id]
        now = self._stage._monotonic()
        if response.audio_started_at is None:
            response.audio_started_at = now
        if response.stream_id is None:
            response.stream_id = self._stage._next_stream_id
            self._stage._next_stream_id += 1
            self._stage.register_playback(response_id, response.stream_id)
            await self._stage._transport_send(
                self._stage._emit(CallStreamStarted(response_id, response.stream_id, output.audio_format))
            )
        self._stage._pending_send += 1
        self._stage._playback.set_pending_send_count(self._stage._pending_send)
        try:
            await self._stage._transport_send(
                self._stage._emit(CallPCM(response_id, response.stream_id, output.data, output.final))
            )
        finally:
            self._stage._pending_send -= 1
            self._stage._playback.set_pending_send_count(self._stage._pending_send)
        if output.final:
            self._stage.playback_final(response_id, response.stream_id)
            self._stage._record_metric(
                CallMetricName.TTS,
                duration_ms=max(0, (self._stage._monotonic() - response.audio_started_at) * 1000),
                labels={"result": CallMetricResult.SUCCEEDED.value},
            )


class _EndingPlanSink:
    def __init__(self):
        self.plans = []

    async def emit(self, plan):
        self.plans.append(plan)
        return d.PlanReceipt(plan_id=plan.plan_id, status=d.PlanAcceptanceStatus.ACCEPTED)


class _EndingOutputSink:
    async def emit(self, output):
        raise d.SinkRejectedError("CallEnding cannot emit output", code=d.SinkRejectionCode.UNSUPPORTED_OUTPUT)
