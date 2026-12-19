"""一轮聊天的播放确认只参与主动发言资格判断，不阻塞交付和下一轮输入。"""

import asyncio
from collections.abc import Callable

from src.stage._playback import PlaybackTracker
from src.utils.logger import get_logger


class ChatPlayback:
    """每轮使用独立实例，连接替换或新输入到来后旧回执不能影响新一轮。"""

    def __init__(self, request_id: str, timeout: float, on_ready: Callable[[], None]) -> None:
        self.request_id = request_id
        self._timeout = timeout
        self._on_ready = on_ready
        self._timer: asyncio.TimerHandle | None = None
        self._tracker = PlaybackTracker[str]()
        self._sent: set[str] = set()
        self._failed = False

    @property
    def ready(self) -> bool:
        return not self._failed and not self._tracker.pending

    def register(self, message_id: str) -> bool:
        if self._failed:
            return False
        self._tracker.register(message_id)
        return True

    def final_sent(self, message_id: str) -> None:
        if self._failed:
            return
        self._tracker.mark_final_sent(message_id)
        self._sent.add(message_id)
        self._refresh_timeout()

    def settle(self, message_id: str, *, stopped: bool) -> None:
        if message_id not in self._sent:
            return
        if stopped:
            self._tracker.stop(message_id)
            get_logger(__name__).warning("聊天音频播放中止 request_id=%s message_id=%s", self.request_id, message_id)
            self.cancel()
            return
        self._tracker.complete(message_id)
        self._sent.remove(message_id)
        self._refresh_timeout()
        if self.ready:
            self._on_ready()

    def _refresh_timeout(self) -> None:
        if self._timer is not None:
            self._timer.cancel()
            self._timer = None
        if self._sent:
            self._timer = asyncio.get_running_loop().call_later(self._timeout, self._expire)

    def _expire(self) -> None:
        get_logger(__name__).warning("聊天音频播放回执超时 request_id=%s pending=%s", self.request_id, len(self._sent))
        self.cancel()

    def cancel(self) -> None:
        self._failed = True
        self._sent.clear()
        self._tracker.close()
        self._refresh_timeout()
