"""用真实统计库和离线 HTTP 传输验证管理员可核对的请求与用量。"""

import asyncio
import json
import sqlite3
import threading
from types import SimpleNamespace

import httpx
import pytest
import requests

from src.domain.model_call import ModelCall
from src.infrastructure.models.decision.interface import BailianDecisionInterface
from src.infrastructure.models.embedding.siliconflow import EmbeddingUnavailable, SiliconFlowEmbeddings
from src.infrastructure.models.llm.interface import OpenAIAPIInterface, RequestsAPIInterface
from src.infrastructure.models.metering import MeteringError
from src.infrastructure.models.llm.module import LLMModule
from src.infrastructure.models.rerank import BailianRerankInterface
from src.infrastructure.observability import ObservabilityService, get_observability_service, set_observability_service


@pytest.fixture
def metrics(tmp_path):
    old = get_observability_service()
    store = ObservabilityService({"db_path": str(tmp_path / "metrics.sqlite")})
    set_observability_service(store)
    try:
        yield store
    finally:
        set_observability_service(old)
        store.close()


def transport(monkeypatch, send):
    client = httpx.AsyncClient
    monkeypatch.setattr(httpx, "AsyncClient", lambda **kw: client(transport=httpx.MockTransport(send), **kw))


@pytest.mark.asyncio
async def test_cancelled_stream_counts_once_before_usage_arrives(monkeypatch, metrics):
    pending = asyncio.Event()

    class Stream(httpx.AsyncByteStream):
        async def __aiter__(self):
            yield b'data: {"id":"completion-1","choices":[{"delta":{"content":"draft"}}]}\n\n'
            pending.set()
            await asyncio.Event().wait()

    def send(request):
        assert metrics.get_llm_summary()["provider_requests"][0]["unfinished"] == 1
        return httpx.Response(200, headers={"x-request-id": "provider-1"}, stream=Stream())

    transport(monkeypatch, send)
    interface = OpenAIAPIInterface({"model": "chat", "api_key": "", "base_url": "https://example.test/v1"})
    interface.api_key = "private-key"
    module = LLMModule("reply", {}, SimpleNamespace(render=lambda: "private-user-text"), interface, stream=True)
    task = asyncio.create_task(module.generate_response(call=ModelCall.server("turn")))
    await asyncio.wait_for(pending.wait(), 3)
    task.cancel()
    with pytest.raises(asyncio.CancelledError):
        await task
    summary = metrics.get_llm_summary()
    (row,) = summary["provider_requests"]
    assert (row["attempts"], row["unfinished"], row["cancelled"], row["missing_usage"]) == (1, 0, 1, 1)
    (item,) = summary["recent_provider_requests"]
    assert item["request_id"] == "provider-1" and item["response_id"] == "completion-1"
    assert item["total_tokens"] is None and item["module"] == "reply"
    assert "private" not in json.dumps(summary)


@pytest.mark.asyncio
async def test_embedding_retry_and_decision_are_separate_from_business_totals(monkeypatch, metrics):
    responses = iter(
        [
            httpx.Response(429, headers={"x-request-id": "limited"}),
            httpx.Response(200, json={"usage": {"total_tokens": 17}, "data": [{"index": 0, "embedding": [1.0]}]}),
            httpx.Response(
                200,
                json={
                    "request_id": "decision-1",
                    "usage": {"input_tokens": 13},
                    "latency_ms": 3,
                    "model": "decision-model",
                    "answers": {"decision": {"type": "choice", "choice": "0"}},
                },
            ),
        ]
    )
    transport(monkeypatch, lambda request: next(responses))
    embed = SiliconFlowEmbeddings(api_key="private", max_attempts=2)
    await embed.aembed_documents([])
    await embed.aembed_documents(["private"])
    decision = BailianDecisionInterface(
        {
            "api_key": "private",
            "model": "decision-model",
            "endpoint": "https://example.test/compatible-mode/v1/systemone",
        }
    )
    await decision.choose("private", ("a", "b"))
    summary = metrics.get_llm_summary()
    rows = {r["kind"]: r for r in summary["provider_requests"]}
    assert rows["embedding"]["attempts"] == 2 and rows["embedding"]["http_errors"] == 1
    assert rows["embedding"]["total_tokens"] == 17 and rows["decision"]["total_tokens"] == 13
    assert summary["totals"]["call_count"] == 0
    assert {r["request_id"] for r in summary["recent_provider_requests"]} == {"limited", None, "decision-1"}


@pytest.mark.asyncio
async def test_rerank_usage_survives_invalid_result_and_transport_errors(monkeypatch, metrics):
    model = BailianRerankInterface(
        {
            "api_key": "test",
            "model": "qwen3.7-text-rerank",
            "timeout_seconds": 1,
            "endpoint": "https://example.test/api/v1/services/rerank/text-rerank/text-rerank",
        }
    )

    def send(request):
        raise httpx.ReadTimeout("private")

    transport(monkeypatch, send)
    with pytest.raises(httpx.ReadTimeout):
        await model.rerank("q", ("doc",))
    monkeypatch.undo()
    transport(
        monkeypatch, lambda request: httpx.Response(200, json={"request_id": "bad", "usage": {"total_tokens": 21}})
    )
    with pytest.raises(ValueError):
        await model.rerank("q", ("doc",))
    (row,) = metrics.get_llm_summary()["provider_requests"]
    assert (row["attempts"], row["network_errors"], row["response_errors"], row["total_tokens"]) == (2, 1, 1, 21)


@pytest.mark.asyncio
@pytest.mark.parametrize("cancel", [True, False])
async def test_completed_request_keeps_usage_on_cancel_and_never_retries_local_write(monkeypatch, metrics, cancel):
    entered, release = asyncio.Event(), threading.Event()
    loop = asyncio.get_running_loop()
    calls = []

    def send(*args, **kwargs):
        calls.append(1)
        loop.call_soon_threadsafe(entered.set)
        assert release.wait(3)
        return httpx.Response(
            200,
            headers={"x-request-id": "known"},
            json={
                "id": "response",
                "choices": [{"message": {"content": "ok"}, "finish_reason": "stop"}],
                "usage": {"total_tokens": 12},
            },
        )

    def locked(*args):
        raise sqlite3.OperationalError("database is locked")

    monkeypatch.setattr(requests, "post", send)
    model = RequestsAPIInterface({"api_key": "test", "max_retries": 2})
    task = asyncio.create_task(model.generate_response("prompt"))
    await asyncio.wait_for(entered.wait(), 2)
    if cancel:
        task.cancel()
    else:
        monkeypatch.setattr(metrics, "finish_provider_request", locked)
    release.set()
    with pytest.raises(asyncio.CancelledError if cancel else MeteringError):
        await task
    assert len(calls) == 1
    (item,) = metrics.get_llm_summary()["recent_provider_requests"]
    if cancel:
        assert (item["status"], item["request_id"], item["total_tokens"]) == ("cancelled", "known", 12)
    else:
        assert item["status"] == "started"


@pytest.mark.asyncio
async def test_embedding_total_timeout_is_not_an_external_cancel(monkeypatch, metrics):
    async def send(request):
        await asyncio.Event().wait()

    transport(monkeypatch, send)
    model = SiliconFlowEmbeddings(api_key="test", total_timeout_seconds=0.1)
    with pytest.raises(EmbeddingUnavailable, match="total_timeout"):
        await model.aembed_documents(["text"])
    (row,) = metrics.get_llm_summary()["provider_requests"]
    assert (row["attempts"], row["network_errors"], row["cancelled"]) == (1, 1, 0)
