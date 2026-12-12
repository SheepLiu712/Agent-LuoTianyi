"""主动发言测试时钟，按指定秒数触发到期回调。"""


class ProactiveClock:
    def __init__(self):
        self.now = 0.0
        self.pending = []

    def schedule(self, delay, callback, generation):
        from unittest.mock import Mock

        handle = Mock()
        self.pending.append((self.now + delay, callback, generation, handle))
        return handle

    def advance(self, seconds):
        self.now += seconds
        pending, self.pending = self.pending, []
        for deadline, callback, generation, handle in pending:
            if deadline <= self.now:
                if not handle.cancel.called:
                    callback(generation)
            else:
                self.pending.append((deadline, callback, generation, handle))
