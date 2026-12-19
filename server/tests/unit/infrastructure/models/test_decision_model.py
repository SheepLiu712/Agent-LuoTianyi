"""注册到技能的完整 HTTP 契约测试；不作为真实模型识别质量证据。"""

import asyncio
import json

import httpx
import pytest

from src.agent.skills.cognitive.singing_decision import SingingDecisionSkill
from src.infrastructure.models.service import LLMService
from src.utils.logger import get_logger

ENDPOINT = "https://workspace.cn-beijing.maas.aliyuncs.com/compatible-mode/v1/systemone"
CONFIG = {
    "available_decision_models": {
        "singing": {
            "endpoint": ENDPOINT,
            "api_key": "test-secret",
            "model": "decision-model",
            "timeout_seconds": 0.2,
        }
    }
}


def response(choice="0"):
    return {
        "model": "decision-model",
        "request_id": "request-test",
        "answers": {"decision": {"type": "choice", "choice": choice}},
        "usage": {"input_tokens": 100},
        "latency_ms": 5.5,
    }


def skill():
    service = LLMService(CONFIG)
    module = service.register_decision_module("SingingDecision", {"decision": {"name": "singing"}})
    return service, module, SingingDecisionSkill(module)


def transport(monkeypatch, handler):
    original = httpx.AsyncClient
    monkeypatch.setattr(
        httpx, "AsyncClient", lambda **kwargs: original(**kwargs, transport=httpx.MockTransport(handler))
    )


@pytest.mark.asyncio
@pytest.mark.parametrize(
    "chosen,expected", [("0", (True, False)), ("1", (False, False)), ("2", (False, True)), ("3", (True, True))]
)
async def test_registered_skill_sends_current_input_and_history_separately(monkeypatch, chosen, expected):
    seen = []

    def handler(request):
        seen.append(request)
        return httpx.Response(200, json=response(chosen))

    transport(monkeypatch, handler)
    _, _, target = skill()
    result = await target.decide("请唱一首开心的歌", conversation_history="之前聊过歌曲甲")
    assert (result.wants_singing, result.asks_singing_capability) == expected
    assert len(seen) == 1
    assert str(seen[0].url) == ENDPOINT
    payload = json.loads(seen[0].content)
    state = json.loads(payload["state"])
    assert state["current_user_input"] == "请唱一首开心的歌"
    assert state["recent_context"] == "之前聊过歌曲甲"
    assert set(payload["questions"]["decision"]["criteria"]) == {"0", "1", "2", "3"}
    assert "你会唱《X》吗" in state["task"] and "能给我唱一下《X》吗" in state["task"]
    assert "messages" not in payload
    assert "song_id" not in vars(result)


@pytest.mark.asyncio
@pytest.mark.parametrize(
    "malformed",
    [
        {},
        {"model": "another"},
        {**response(), "answers": {}},
        response("unknown"),
        response(0),
        {**response(), "usage": {}},
        {**response(), "latency_ms": float("nan")},
        {**response(), "answers": {"decision": {"type": "noul", "noul": 0}}},
    ],
)
async def test_malformed_response_propagates_without_false(monkeypatch, malformed):
    transport(monkeypatch, lambda _: httpx.Response(200, content=json.dumps(malformed).encode()))
    _, _, target = skill()
    with pytest.raises(ValueError):
        await target.decide("会不会唱歌？")


@pytest.mark.asyncio
@pytest.mark.parametrize("status", [401, 403, 404, 429, 500])
async def test_http_failure_is_not_retried_or_converted_to_no_singing(monkeypatch, status):
    requests = []

    def handler(request):
        requests.append(request)
        return httpx.Response(status, json={"code": "error"})

    transport(monkeypatch, handler)
    _, _, target = skill()
    with pytest.raises(httpx.HTTPStatusError):
        await target.decide("唱首歌")
    assert len(requests) == 1


@pytest.mark.asyncio
async def test_timeout_and_cancellation_propagate(monkeypatch):
    async def slow(request):
        await asyncio.sleep(10)
        return httpx.Response(200, json=response())

    transport(monkeypatch, slow)
    _, _, target = skill()
    with pytest.raises(asyncio.TimeoutError):
        await target.decide("唱歌")
    task = asyncio.create_task(target.decide("唱歌"))
    await asyncio.sleep(0)
    task.cancel()
    with pytest.raises(asyncio.CancelledError):
        await task


@pytest.mark.asyncio
@pytest.mark.parametrize(
    "state,choices", [("", ("是", "否")), ("判断", ["是", "否"]), ("判断", ("是", "是")), ("判断", ("是", ""))]
)
async def test_bad_choice_input_fails_before_network(state, choices, monkeypatch):
    transport(monkeypatch, lambda _: pytest.fail("非法输入不应发送请求"))
    _, module, _ = skill()
    with pytest.raises(ValueError):
        await module.choose(state, choices)


def test_registration_and_configuration_fail_fast():
    service, _, _ = skill()
    with pytest.raises(ValueError, match="已注册"):
        service.register_decision_module("SingingDecision", {"decision": {"name": "singing"}})
    with pytest.raises(ValueError, match="未找到"):
        service.register_decision_module("Missing", {"decision": {"name": "missing"}})
    for key, value in (
        ("endpoint", "$BAILIAN_DECISION_ENDPOINT"),
        ("api_key", "$QWEN_API_KEY"),
        ("endpoint", "https://example.test/chat/completions"),
        ("model", "qwen-plus"),
    ):
        config = {**CONFIG["available_decision_models"]["singing"], key: value}
        with pytest.raises(ValueError):
            LLMService({"available_decision_models": {"singing": config}})


@pytest.mark.asyncio
async def test_metrics_record_usage_without_prompt_or_credentials(monkeypatch):
    import logging

    records = []

    class Capture(logging.Handler):
        def emit(self, record):
            records.append(record)

    transport(monkeypatch, lambda _: httpx.Response(200, json=response()))
    _, _, target = skill()
    logger = get_logger("src.infrastructure.models.decision.module")
    handler = Capture()
    logger.addHandler(handler)
    try:
        await target.decide("私人内容不能记录", conversation_history="私人历史")
    finally:
        logger.removeHandler(handler)
    metrics = [r.decision_metrics for r in records if hasattr(r, "decision_metrics")]
    assert metrics[0]["input_tokens"] == 100
    assert metrics[0]["request_id"] == "request-test"
    output = json.dumps(metrics, ensure_ascii=False) + " ".join(r.getMessage() for r in records)
    assert all(secret not in output for secret in ("私人内容", "私人历史", "test-secret"))
