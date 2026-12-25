"""主动取消不触发运维错误告警，真实故障仍可见。"""

import asyncio
import logging
from unittest.mock import AsyncMock

import pytest

from src.infrastructure.models.decision import module as decision
from src.infrastructure.models.embedding import module as embedding


@pytest.mark.asyncio
@pytest.mark.parametrize("module", [decision, embedding])
async def test_model_cancellation_does_not_raise_false_alarm(module, caplog):
    provider = AsyncMock(model="test")
    if module is decision:
        method = provider.choose
        invoke = decision.DecisionModule("test", provider).choose
        args = ("决策", ("是", "否"))
    else:
        method = provider.aembed_documents
        invoke = embedding.EmbeddingModule("test", provider).aembed_documents
        args = (["检索"],)
    module.logger.addHandler(caplog.handler)
    try:
        method.side_effect = asyncio.CancelledError()
        with pytest.raises(asyncio.CancelledError):
            await invoke(*args)
        assert not [r for r in caplog.records if r.levelno >= logging.ERROR]
        method.side_effect = TimeoutError()
        with pytest.raises(TimeoutError):
            await invoke(*args)
        assert any(r.levelno == logging.ERROR and "TimeoutError" in r.getMessage() for r in caplog.records)
    finally:
        module.logger.removeHandler(caplog.handler)
