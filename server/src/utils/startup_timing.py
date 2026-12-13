"""记录并行启动阶段实际起止时间，重叠阶段不能直接求和。"""

import time
from contextlib import contextmanager

from src.utils.logger import get_logger


def record_phase(name: str, started: float, finished: float, *, succeeded: bool = True) -> None:
    get_logger(__name__).info(
        "启动阶段 phase=%s start=%.3f duration_ms=%.1f status=%s",
        name,
        started,
        (finished - started) * 1000,
        "ok" if succeeded else "failed",
    )


@contextmanager
def startup_phase(name: str):
    """使用单调时钟记录耗时，异常原样传播。"""
    started = time.monotonic()
    succeeded = False
    try:
        yield
        succeeded = True
    finally:
        record_phase(name, started, time.monotonic(), succeeded=succeeded)
