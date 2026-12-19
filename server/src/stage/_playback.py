"""按交互跟踪客户端播放，区分发送完成、实际播完和停播。"""

from collections.abc import Hashable
from enum import Enum, auto
from typing import Generic, TypeVar

_Key = TypeVar("_Key", bound=Hashable)


class PlaybackSettlementError(ValueError):
    """播放回执与已登记的音频状态不符。"""


class _State(Enum):
    SENDING = auto()
    SENT = auto()
    COMPLETED = auto()
    STOPPED = auto()


class PlaybackTracker(Generic[_Key]):
    """调用方提供交互内唯一的消息或音频流身份，保留终态用于识别迟到和重复回执。"""

    def __init__(self) -> None:
        self._states: dict[_Key, _State] = {}

    @property
    def pending(self) -> tuple[_Key, ...]:
        return tuple(key for key, state in self._states.items() if state in (_State.SENDING, _State.SENT))

    def register(self, key: _Key) -> None:
        if key in self._states:
            raise PlaybackSettlementError("playback stream is already registered")
        self._states[key] = _State.SENDING

    def mark_final_sent(self, key: _Key) -> None:
        if self._require(key) is _State.SENDING:
            self._states[key] = _State.SENT

    def complete(self, key: _Key) -> bool:
        """只有首次确认已发送尾包的音频才返回 True。"""
        state = self._require(key)
        if state is _State.SENDING:
            raise PlaybackSettlementError("playback cannot complete before final was sent")
        if state is not _State.SENT:
            return False
        self._states[key] = _State.COMPLETED
        return True

    def stop(self, key: _Key) -> bool:
        if self._require(key) in (_State.STOPPED, _State.COMPLETED):
            return False
        self._states[key] = _State.STOPPED
        return True

    def close(self) -> None:
        self._states.clear()

    def _require(self, key: _Key) -> _State:
        try:
            return self._states[key]
        except KeyError as error:
            raise PlaybackSettlementError("unknown playback stream") from error
