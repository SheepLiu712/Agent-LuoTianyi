"""验证文本重排的配置、HTTP 协议及调用失败。"""

import asyncio
import json
from unittest.mock import AsyncMock

import httpx
import pytest

from src.infrastructure.config.secrets import SecretStore
from src.infrastructure.config.validation import RuntimeConfigValidator
from src.infrastructure.models.rerank import BailianRerankInterface, RerankHit, RerankModule
from src.infrastructure.models.service import LLMService

CONFIG = {
    "endpoint": "https://example.com/api/v1/services/rerank/text-rerank/text-rerank",
    "model": "gte-rerank-v2",
    "api_key": "test-key",
    "timeout_seconds": 2,
}
TEXTS = ("周末天气", "修改讲稿")


def mock_http(monkeypatch, handler):
    client = httpx.AsyncClient
    monkeypatch.setattr(httpx, "AsyncClient", lambda **kwargs: client(transport=httpx.MockTransport(handler), **kwargs))


@pytest.mark.asyncio
async def test_bailian_http_contract_through_registered_module(monkeypatch):
    requests = []

    def handle(request):
        requests.append(request)
        return httpx.Response(200, json={"output": {"results": [{"index": 1, "relevance_score": 0.9}]}})

    mock_http(monkeypatch, handle)
    service = LLMService({"available_rerankers": {"bailian-text": CONFIG}})
    module = service.register_rerank_module("Memory", {"rerank": {"name": "bailian-text"}})
    assert await module.rerank("答辩准备", TEXTS) == (RerankHit(1, 0.9),)
    (request,) = requests
    assert request.method == "POST"
    assert str(request.url) == CONFIG["endpoint"]
    assert request.headers["Authorization"] == "Bearer test-key"
    assert request.extensions["timeout"]["read"] == CONFIG["timeout_seconds"]
    assert json.loads(request.content) == {
        "model": "gte-rerank-v2",
        "input": {"query": "答辩准备", "documents": list(TEXTS)},
        "parameters": {"top_n": 2, "return_documents": False},
    }
    with pytest.raises(ValueError, match="已注册"):
        service.register_rerank_module("Memory", {"rerank": {"name": "bailian-text"}})
    assert service.rerank_modules["Memory"] is module
    with pytest.raises(ValueError, match="未找到"):
        service.register_rerank_module("Other", {"rerank": {"name": "missing"}})


@pytest.mark.asyncio
@pytest.mark.parametrize(
    "body",
    [
        {"code": "InvalidParameter"},
        {"output": {"results": {}}},
        {"output": {"results": [{"index": True, "relevance_score": 1}]}},
        {"output": {"results": [{"index": -1, "relevance_score": 1}]}},
        {"output": {"results": [{"index": 2, "relevance_score": 1}]}},
        {"output": {"results": [{"index": 0, "relevance_score": "0.9"}]}},
        {"output": {"results": [{"index": 0, "relevance_score": float("nan")}]}},
        {"output": {"results": [{"index": 0, "relevance_score": 1}] * 2}},
    ],
)
async def test_bailian_rejects_malformed_response(monkeypatch, body):
    mock_http(monkeypatch, lambda _: httpx.Response(200, content=json.dumps(body).encode()))
    with pytest.raises(ValueError):
        await BailianRerankInterface(CONFIG).rerank("答辩准备", TEXTS)


@pytest.mark.asyncio
async def test_bailian_propagates_http_failure_and_timeout(monkeypatch):
    responses = []

    async def handle(request):
        responses.append(request)
        if len(responses) == 1:
            return httpx.Response(429)
        await asyncio.sleep(10)

    mock_http(monkeypatch, handle)
    interface = BailianRerankInterface({**CONFIG, "timeout_seconds": 0.01})
    with pytest.raises(httpx.HTTPStatusError):
        await interface.rerank("答辩准备", TEXTS)
    assert len(responses) == 1
    with pytest.raises(asyncio.TimeoutError):
        await interface.rerank("答辩准备", TEXTS)
    assert len(responses) == 2


@pytest.mark.parametrize(
    "field,value",
    [
        ("endpoint", "http://example.com"),
        ("endpoint", "https://secret@example.com"),
        ("endpoint", "https:///api/v1"),
        ("api_key", ""),
        ("api_key", " $UNEXPANDED"),
        ("model", None),
        ("timeout_seconds", None),
        ("timeout_seconds", True),
        ("timeout_seconds", float("inf")),
        ("timeout_seconds", 0),
        ("timeout_seconds", "2"),
        ("api_type", "unknown"),
    ],
)
def test_invalid_config_fails_at_registration(field, value):
    with pytest.raises(ValueError):
        LLMService({"available_rerankers": {"bad": {**CONFIG, field: value}}})


def test_runtime_config_validates_optional_rerank_collection(tmp_path):
    assert LLMService({}).rerank_interfaces == {}
    validator = RuntimeConfigValidator(root_dir=tmp_path, secret_store=SecretStore(tmp_path / "secrets.json"))
    for config, expected in (
        ({}, []),
        ({"available_rerankers": None}, [("available_rerankers", "error")]),
        ({"available_rerankers": {"test": CONFIG}}, [("rerank.test", "ok")]),
        ({"available_rerankers": {"test": {**CONFIG, "api_key": "$MISSING"}}}, [("rerank.test", "error")]),
    ):
        items = validator.validate({"llm_service": config})["items"]
        assert [(item["name"], item["status"]) for item in items if "rerank" in item["name"]] == expected


@pytest.mark.asyncio
async def test_module_checks_text_and_each_interface_response():
    interface = AsyncMock()
    module = RerankModule("Memory", interface)
    for query, texts in ((" ", TEXTS), ("答辩", ()), ("答辩", list(TEXTS)), ("答辩", (" ",))):
        with pytest.raises(ValueError):
            await module.rerank(query, texts)
    interface.rerank.assert_not_awaited()
    for hits in ((RerankHit(2, 1.0),), (RerankHit(0, float("inf")),), (RerankHit(0, 1.0),) * 2):
        interface.rerank.return_value = hits
        with pytest.raises(ValueError):
            await module.rerank("答辩", TEXTS)
    interface.rerank.return_value = ()
    assert await module.rerank("答辩", TEXTS) == ()
