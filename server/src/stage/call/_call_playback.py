"""通话播放回执和沉默计时资格。"""

from __future__ import annotations

import time
from collections.abc import Callable
from dataclasses import dataclass

from src.domain.call import CallState
from src.stage._playback import PlaybackSettlementError, PlaybackTracker

_SILENCE_SECONDS = 5.0


@dataclass(frozen=True, slots=True)
class PlaybackCompletion:
    accepted: bool
    duplicate: bool
    silence_started_at: float | None


class CallPlaybackCoordinator:
    """Tracks server utterances and exposes silence eligibility without timers or I/O."""

    def __init__(self, *, monotonic: Callable[[], float] = time.monotonic) -> None:
        self._monotonic = monotonic
        self._streams = PlaybackTracker[tuple[str, int]]()
        self._pending_send = 0
        self._generating = 0
        self._maintaining = 0
        self._user_speaking = False
        self._unfinished_user_turns = 0
        self._state = CallState.ACTIVE
        self._silence_started_at: float | None = None
        self._has_completion_qualification = False
        self._speech_completion_qualification = False
        self._reconnect_resume_required = False

    @property
    def silence_started_at(self) -> float | None:
        return self._silence_started_at

    @property
    def pending_streams(self) -> tuple[tuple[str, int], ...]:
        return self._streams.pending

    def register_stream(self, response_id: str, stream_id: int) -> None:
        self._streams.register(self._identity(response_id, stream_id))
        self._invalidate_silence_qualification()

    def mark_final_sent(self, response_id: str, stream_id: int) -> None:
        self._streams.mark_final_sent(self._identity(response_id, stream_id))

    def settle_stopped_stream(self, response_id: str, stream_id: int) -> bool:
        if not self._streams.stop(self._identity(response_id, stream_id)):
            return False
        self._refresh_silence()
        return True

    def complete_playback(self, response_id: str, stream_id: int) -> PlaybackCompletion:
        if not self._streams.complete(self._identity(response_id, stream_id)):
            return PlaybackCompletion(True, True, self._silence_started_at)
        # 新轮已播完的事实不能被旧轮尚未收到的停播回执覆盖。待播集合只决定何时起算。
        self._has_completion_qualification = True
        return PlaybackCompletion(True, False, self._refresh_silence())

    def set_pending_send_count(self, count: int) -> None:
        value = self._count(count, "pending_send_count")
        if value > 0:
            self._invalidate_silence_qualification()
        self._pending_send = value
        self._refresh_silence()

    def set_generation_count(self, count: int) -> None:
        value = self._count(count, "generation_count")
        if value > 0:
            self._invalidate_silence_qualification()
        self._generating = value
        self._refresh_silence()

    def set_maintenance_count(self, count: int) -> None:
        """维护只暂停沉默计时，不撤销实际播放完成的事实。"""
        self._maintaining = self._count(count, "maintenance_count")
        self._refresh_silence()

    def set_user_speaking(self, speaking: bool) -> None:
        if not isinstance(speaking, bool):
            raise TypeError("speaking must be bool")
        if speaking:
            completed_before_speech = self._has_completion_qualification
            self._invalidate_silence_qualification()
            self._speech_completion_qualification = completed_before_speech
        self._user_speaking = speaking
        self._refresh_silence()

    def finish_invalid_user_speech(self) -> None:
        """Restore only real completion suspended by this invalid speech.

        New output or a valid turn invalidates the saved qualification. A
        normal speech stop may precede an empty final transcript; it must not
        restore qualification before the invalid result arrives.
        """
        self._has_completion_qualification |= self._speech_completion_qualification
        self._speech_completion_qualification = False
        self._user_speaking = False
        self._refresh_silence()

    def set_unfinished_user_turn_count(self, count: int) -> None:
        value = self._count(count, "unfinished_user_turn_count")
        if value > 0:
            self._invalidate_silence_qualification()
        self._unfinished_user_turns = value
        self._refresh_silence()

    def set_call_state(self, state: CallState) -> None:
        if not isinstance(state, CallState):
            raise TypeError("state must be CallState")
        self._state = state
        if state is CallState.RECONNECTING:
            self._silence_started_at = None
            self._reconnect_resume_required = True
        self._refresh_silence()

    def restore_silence_after_reconnect(self, *, started_at: float) -> None:
        """重连后重新计满沉默时间。仍有未播完的音频时，由后续播放回执确定起点。"""
        if self._state is not CallState.ACTIVE:
            raise PlaybackSettlementError("silence can only resume while call is active")
        if not self._reconnect_resume_required:
            raise PlaybackSettlementError("no reconnect silence baseline is pending")
        if not isinstance(started_at, (int, float)):
            raise TypeError("started_at must be monotonic seconds")
        self._reconnect_resume_required = False
        self._silence_started_at = float(started_at) if self._is_silence_eligible() else None

    def silence_elapsed(self, *, now: float | None = None) -> bool:
        if self._silence_started_at is None or self._state is not CallState.ACTIVE:
            return False
        current = self._monotonic() if now is None else now
        return current - self._silence_started_at >= _SILENCE_SECONDS

    def close(self) -> None:
        self._streams.close()
        self._pending_send = 0
        self._generating = 0
        self._maintaining = 0
        self._user_speaking = False
        self._unfinished_user_turns = 0
        self._silence_started_at = None
        self._has_completion_qualification = False
        self._speech_completion_qualification = False
        self._reconnect_resume_required = False

    def _refresh_silence(self) -> float | None:
        if not self._is_silence_eligible():
            self._silence_started_at = None
        elif self._silence_started_at is None and not self._reconnect_resume_required:
            self._silence_started_at = self._monotonic()
        return self._silence_started_at

    def _is_silence_eligible(self) -> bool:
        return (
            self._state is CallState.ACTIVE
            and self._has_completion_qualification
            and not self._reconnect_resume_required
            and not self.pending_streams
            and self._pending_send == 0
            and self._generating == 0
            and self._maintaining == 0
            and not self._user_speaking
            and self._unfinished_user_turns == 0
        )

    def _invalidate_silence_qualification(self) -> None:
        self._has_completion_qualification = False
        self._speech_completion_qualification = False
        self._silence_started_at = None

    @staticmethod
    def _identity(response_id: str, stream_id: int) -> tuple[str, int]:
        if not isinstance(response_id, str) or not response_id.strip():
            raise ValueError("response_id must be nonblank")
        if type(stream_id) is not int or stream_id < 0:
            raise ValueError("stream_id must be a non-negative integer")
        return response_id, stream_id

    @staticmethod
    def _count(value: int, name: str) -> int:
        if type(value) is not int or value < 0:
            raise ValueError(f"{name} must be a non-negative integer")
        return value
