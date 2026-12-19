"""ClientLLMExecutor 与 LLMModule/VLMModule 客户端委托的单元测试。"""

import asyncio
import inspect
import json
from types import SimpleNamespace

import pytest

from src.adapter.websocket.chat.client_model_executor import (
    ClientLLMError,
    ClientLLMExecutor,
    ClientLLMTimeout,
    ClientLLMUnavailable,
    _looks_like_key_error,
)
from src.domain.model_call import ModelCall
from src.infrastructure.models.llm.interface import LLMAPIInterface
from src.infrastructure.models.llm.module import LLMModule
from src.infrastructure.models.service import LLMService
from src.infrastructure.models.vlm.interface import VLMAPIInterface
from src.infrastructure.models.vlm.module import VLMModule
from src.infrastructure.observability import trace_context_scope
from src.world.citywalk.llm_modules import CitywalkLLMModules


class FakeWebSocket:
    def __init__(self):
        self.sent_events = []

    async def send(self, message):
        self.sent_events.append(json.loads(message))


class FakeStream:
    def __init__(self, websocket, client_mode=None):
        self.ws_connection = self._as_connection(websocket, client_mode)

    def is_connection_lost(self):
        return False

    def lost_connection(self, ws_connection=None):
        if ws_connection is not None and self.ws_connection is not ws_connection:
            return False
        if self.ws_connection is None:
            return False
        self.ws_connection = None
        return True

    def reconnect(self, websocket, client_mode=None):
        self.ws_connection = self._as_connection(websocket, client_mode)

    @staticmethod
    def _as_connection(websocket, client_mode=None):
        if hasattr(websocket, "websocket"):
            websocket.client_mode = dict(client_mode or getattr(websocket, "client_mode", None) or {"types": []})
            return websocket
        return SimpleNamespace(
            websocket=websocket,
            send=websocket.send,
            client_mode=dict(client_mode or {"types": []}),
        )


class FakeStreamManager:
    def __init__(self, stream=None):
        self.stream = stream

    def __call__(self, user_id):
        return None if self.stream is None else self.stream.ws_connection


class FakeDelegateExecutor:
    """记录 delegate 调用，可配置返回结果或抛错。"""

    _DEFAULT_RESULT = {
        "content": "client-answer",
        "usage": {},
        "response_time_s": 0.1,
    }

    def __init__(self, result=_DEFAULT_RESULT, error=None):
        self.result = result
        self.error = error
        self.calls = []
        self.notices = []

    async def delegate(self, *, call, **kwargs):
        self.calls.append((call.user_id, kwargs))
        if self.error is not None:
            raise self.error
        return self.result

    async def notify_user(self, user_id, message, connection=None):
        self.notices.append((user_id, message, connection))


class FakeInner:
    default_parameters = {}

    def __init__(self):
        self.calls = 0

    def get_interface_info(self):
        return {"type": "fake", "model": "x", "base_url": "http://fake"}

    async def generate_response(
        self,
        prompt,
        params=None,
        enable_thinking=False,
        use_json=False,
        **kwargs,
    ):
        self.calls += 1
        return {"content": "inner-answer", "usage": None, "response_time_s": 0.1}


class FakeVLMInner:
    default_parameters = {}

    def __init__(self):
        self.calls = 0

    def get_interface_info(self):
        return {"type": "fake", "model": "x", "base_url": "http://fake"}

    async def generate_response(self, prompt, image_base64=None, **kwargs):
        self.calls += 1
        return {"content": "inner-vlm-answer", "usage": {}, "response_time_s": 0.1}


class FakePromptTemplate:
    def __init__(self, variables=("character_name", "input_text")):
        self._variables = list(variables)

    def render(self, **kwargs):
        return f"prompt:{kwargs}"

    def get_variables(self):
        return self._variables


@pytest.fixture
def executor():
    return ClientLLMExecutor(timeout_seconds=1.0)


@pytest.fixture
def fake_ws():
    return FakeWebSocket()


def test_on_llm_response_is_sync():
    assert not inspect.iscoroutinefunction(ClientLLMExecutor.on_llm_response)


def test_error_classification():
    assert _looks_like_key_error("LLM provider returned HTTP 401: invalid api key") is True
    assert _looks_like_key_error("HTTP 403 Access denied") is True
    assert _looks_like_key_error("connection refused") is False


@pytest.mark.asyncio
async def test_delegate_returns_none_when_not_configured_or_disabled(executor, fake_ws):
    executor.bind(FakeStreamManager(FakeStream(fake_ws, client_mode={"types": []})))
    assert (
        await executor.delegate(call=ModelCall.chat("r", "u1"), module="m", model_type="", prompt="p", params=None)
        is None
    )
    assert (
        await executor.delegate(
            call=ModelCall.chat("r", "u1"), module="m", model_type="对话模型", prompt="p", params=None
        )
        is None
    )

    executor.bind(FakeStreamManager(None))
    assert (
        await executor.delegate(
            call=ModelCall.chat("r", "u1"), module="m", model_type="对话模型", prompt="p", params=None
        )
        is None
    )
    assert fake_ws.sent_events == []


@pytest.mark.asyncio
async def test_delegate_sends_type_payload_without_provider(executor, fake_ws):
    stream = FakeStream(fake_ws, client_mode={"types": ["对话模型"]})
    executor.bind(FakeStreamManager(stream))
    task = asyncio.create_task(
        executor.delegate(
            call=ModelCall.chat("r", "u1"),
            module="main_chat",
            model_type="对话模型",
            prompt="hello",
            params={"temperature": 0.7},
            enable_thinking=True,
            use_json=True,
        )
    )
    await asyncio.sleep(0)
    assert len(fake_ws.sent_events) == 1
    event = fake_ws.sent_events[0]
    assert event["type"] == "llm_request"
    payload = event["payload"]
    assert payload["module"] == "main_chat"
    assert payload["type"] == "对话模型"
    assert payload["model_kind"] == "llm"
    assert payload["prompt"] == "hello"
    assert payload["params"] == {"temperature": 0.7}
    assert payload["enable_thinking"] is True
    assert payload["use_json"] is True
    assert "provider" not in payload
    assert "image_base64" not in payload

    request_id = payload["request_id"]
    executor.on_llm_response(
        {"request_id": request_id, "content": "ok", "usage": None}, connection=stream.ws_connection
    )
    result = await task
    assert result["content"] == "ok"


@pytest.mark.asyncio
async def test_delegate_includes_image_base64(executor, fake_ws):
    stream = FakeStream(fake_ws, client_mode={"types": ["图片理解模型"]})
    other = FakeWebSocket()
    stranger = FakeStream(other, client_mode={"types": ["图片理解模型"]})
    executor.bind(lambda uid: (stream if uid == "u1" else stranger).ws_connection)
    inner = FakeVLMInner()
    module = VLMModule(
        "image_understanding",
        {"vlm": {"name": "x", "client_model_type": "图片理解模型"}},
        FakePromptTemplate(),
        inner,
        client_llm_executor=executor,
    )
    with trace_context_scope(trace_id="wrong", user_id="other"):
        task = asyncio.create_task(
            module.generate_response(call=ModelCall.chat("r", "u1"), image_base64="data:image/png;base64,AAA")
        )
    await asyncio.sleep(0)
    payload = fake_ws.sent_events[0]["payload"]
    assert payload["type"] == "图片理解模型"
    assert payload["model_kind"] == "vlm"
    assert payload["image_base64"] == "data:image/png;base64,AAA"
    request_id = payload["request_id"]
    executor.on_llm_response(
        {"request_id": request_id, "content": "desc", "usage": None}, connection=stream.ws_connection
    )
    result = await task
    assert result["content"] == "desc" and result["usage"] is None
    assert inner.calls == 0 and not other.sent_events


@pytest.mark.asyncio
async def test_delegate_error_raises_without_fallback(executor, fake_ws):
    stream = FakeStream(fake_ws, client_mode={"types": ["对话模型"]})
    executor.bind(FakeStreamManager(stream))
    task = asyncio.create_task(
        executor.delegate(call=ModelCall.chat("r", "u1"), module="m", model_type="对话模型", prompt="p", params=None)
    )
    await asyncio.sleep(0)
    request_id = fake_ws.sent_events[0]["payload"]["request_id"]
    executor.on_llm_response({"request_id": request_id, "error": "HTTP 401 bad key"}, connection=stream.ws_connection)
    with pytest.raises(ClientLLMError):
        await task


@pytest.mark.asyncio
async def test_delegate_timeout(fake_ws):
    executor = ClientLLMExecutor(timeout_seconds=0.05)
    executor.bind(FakeStreamManager(FakeStream(fake_ws, client_mode={"types": ["对话模型"]})))
    with pytest.raises(ClientLLMTimeout):
        await executor.delegate(
            call=ModelCall.chat("r", "u1"), module="m", model_type="对话模型", prompt="p", params=None
        )


@pytest.mark.asyncio
async def test_delegate_send_failure_raises_unavailable(executor):
    class BrokenWebSocket:
        async def send(self, message):
            raise RuntimeError("socket closed")

    executor.bind(FakeStreamManager(FakeStream(BrokenWebSocket(), client_mode={"types": ["对话模型"]})))
    with pytest.raises(ClientLLMUnavailable):
        await executor.delegate(
            call=ModelCall.chat("r", "u1"), module="m", model_type="对话模型", prompt="p", params=None
        )


@pytest.mark.asyncio
async def test_clear_user_fails_pending(executor, fake_ws):
    stream = FakeStream(fake_ws, client_mode={"types": ["对话模型"]})
    executor.bind(FakeStreamManager(stream))
    task = asyncio.create_task(
        executor.delegate(call=ModelCall.chat("r", "u1"), module="m", model_type="对话模型", prompt="p", params=None)
    )
    await asyncio.sleep(0)
    executor.clear_user("u1", stream.ws_connection)
    with pytest.raises(ClientLLMUnavailable):
        await task


@pytest.mark.asyncio
async def test_llm_module_delegates_when_type_configured():
    executor = FakeDelegateExecutor()
    inner = FakeInner()
    module = LLMModule(
        "m",
        {"name": "x", "client_model_type": "对话模型"},
        FakePromptTemplate(),
        inner,
        client_llm_executor=executor,
    )
    result = await module.generate_response(call=ModelCall.chat("r", "u1"), character_name="洛天依", input_text="你好")
    assert result == "client-answer"
    assert len(executor.calls) == 1
    _, kwargs = executor.calls[0]
    assert kwargs["model_type"] == "对话模型"
    assert kwargs["model_kind"] == "llm"
    assert kwargs["module"] == "m"
    assert inner.calls == 0


@pytest.mark.asyncio
async def test_llm_module_direct_connect_when_type_empty():
    executor = FakeDelegateExecutor()
    inner = FakeInner()
    module = LLMModule(
        "m",
        {"name": "x"},
        FakePromptTemplate(),
        inner,
        client_llm_executor=executor,
    )
    result = await module.generate_response(call=ModelCall.chat("r", "u1"), character_name="洛天依", input_text="你好")
    assert result == "inner-answer"
    assert executor.calls == []
    assert inner.calls == 1


@pytest.mark.asyncio
async def test_llm_module_delegate_none_falls_back_to_inner():
    executor = FakeDelegateExecutor(result=None)
    inner = FakeInner()
    module = LLMModule(
        "m",
        {"name": "x", "client_model_type": "对话模型"},
        FakePromptTemplate(),
        inner,
        client_llm_executor=executor,
    )
    result = await module.generate_response(call=ModelCall.chat("r", "u1"), character_name="洛天依", input_text="你好")
    assert result == "inner-answer"
    assert inner.calls == 1


@pytest.mark.asyncio
async def test_llm_module_client_error_falls_back_with_notice(monkeypatch):
    executor = FakeDelegateExecutor(error=ClientLLMError("HTTP 401 invalid api key"))
    inner = FakeInner()
    module = LLMModule(
        "m",
        {"name": "x", "client_model_type": "对话模型"},
        FakePromptTemplate(),
        inner,
        client_llm_executor=executor,
    )
    result = await module.generate_response(call=ModelCall.chat("r", "u1"), character_name="洛天依", input_text="你好")
    assert result == "inner-answer"
    assert inner.calls == 1
    assert len(executor.notices) == 1
    user_id, message, _connection = executor.notices[0]
    assert user_id == "u1"
    assert "已自动改用服务端配置" in message
    assert "API Key" in message


@pytest.mark.asyncio
async def test_llm_module_timeout_falls_back_with_notice(monkeypatch):
    executor = FakeDelegateExecutor(error=ClientLLMTimeout("timed out"))
    inner = FakeInner()
    module = LLMModule(
        "m",
        {"name": "x", "client_model_type": "对话模型"},
        FakePromptTemplate(),
        inner,
        client_llm_executor=executor,
    )
    result = await module.generate_response(call=ModelCall.chat("r", "u1"), character_name="洛天依", input_text="你好")
    assert result == "inner-answer"
    assert inner.calls == 1
    assert len(executor.notices) == 1
    assert "已自动改用服务端配置" in executor.notices[0][1]


@pytest.mark.asyncio
async def test_llm_module_client_error_without_user_skips_notice():
    executor = FakeDelegateExecutor(error=ClientLLMError("boom"))
    inner = FakeInner()
    module = LLMModule(
        "m",
        {"name": "x", "client_model_type": "对话模型"},
        FakePromptTemplate(),
        inner,
        client_llm_executor=executor,
    )
    result = await module.generate_response(call=ModelCall.task(), character_name="洛天依", input_text="你好")
    assert result == "inner-answer"
    assert inner.calls == 1
    assert executor.notices == []
    assert executor.calls == []


@pytest.mark.asyncio
async def test_vlm_module_delegates_with_image():
    executor = FakeDelegateExecutor()
    inner = FakeVLMInner()
    module = VLMModule(
        "v",
        {"vlm": {"name": "x", "client_model_type": "图片理解模型"}},
        FakePromptTemplate(),
        inner,
        client_llm_executor=executor,
    )
    with trace_context_scope(trace_id="wrong", user_id="other"):
        result = await module.generate_response(
            call=ModelCall.chat("r", "u1"),
            image_base64="data:image/png;base64,AAA",
            user_text="这是什么",
        )
    assert executor.calls[0][0] == "u1"
    assert result["content"] == "client-answer"
    _, kwargs = executor.calls[0]
    assert kwargs["model_type"] == "图片理解模型"
    assert kwargs["model_kind"] == "vlm"
    assert kwargs["image_base64"] == "data:image/png;base64,AAA"
    assert inner.calls == 0


@pytest.mark.asyncio
async def test_vlm_module_client_error_falls_back_with_notice(monkeypatch):
    executor = FakeDelegateExecutor(error=ClientLLMError("HTTP 503 overloaded"))
    inner = FakeVLMInner()
    module = VLMModule(
        "v",
        {"vlm": {"name": "x", "client_model_type": "图片理解模型"}},
        FakePromptTemplate(),
        inner,
        client_llm_executor=executor,
    )
    result = await module.generate_response(
        call=ModelCall.chat("r", "u1"),
        image_base64="data:image/png;base64,AAA",
        user_text="这是什么",
    )
    assert result["content"] == "inner-vlm-answer"
    assert inner.calls == 1
    assert len(executor.notices) == 1
    assert "已自动改用服务端配置" in executor.notices[0][1]


@pytest.mark.asyncio
async def test_vlm_module_direct_connect_when_type_empty():
    executor = FakeDelegateExecutor()
    inner = FakeVLMInner()
    module = VLMModule(
        "v",
        {"vlm": {"name": "x"}},
        FakePromptTemplate(),
        inner,
        client_llm_executor=executor,
    )
    result = await module.generate_response(
        call=ModelCall.chat("r", "u1"),
        image_base64="data:image/png;base64,AAA",
        user_text="这是什么",
    )
    assert result["content"] == "inner-vlm-answer"
    assert executor.calls == []
    assert inner.calls == 1


def test_llm_service_does_not_wrap_interfaces(monkeypatch):
    monkeypatch.setattr(
        "src.infrastructure.models.service.LLMAPIFactory.create_interface",
        staticmethod(lambda config: FakeInner()),
    )
    monkeypatch.setattr(
        "src.infrastructure.models.service.VLMAPIFactory.create_interface",
        staticmethod(lambda config: FakeVLMInner()),
    )
    service = LLMService(
        {
            "available_llms": {"a": {}},
            "available_vlms": {"v": {}},
            "client_model_types": [],
        },
        client_llm_executor=ClientLLMExecutor(),
    )
    assert isinstance(service.llm_interfaces["a"], FakeInner)
    assert isinstance(service.vlm_interfaces["v"], FakeVLMInner)
    assert not hasattr(service.llm_interfaces["a"], "delegate")


def test_llm_service_interfaces_are_llm_vlm_types(monkeypatch):
    monkeypatch.setattr(
        "src.infrastructure.models.service.LLMAPIFactory.create_interface",
        staticmethod(lambda config: FakeInner()),
    )
    monkeypatch.setattr(
        "src.infrastructure.models.service.VLMAPIFactory.create_interface",
        staticmethod(lambda config: FakeVLMInner()),
    )
    service = LLMService({"available_llms": {"a": {}}, "available_vlms": {"v": {}}})
    assert isinstance(service.llm_interfaces["a"], LLMAPIInterface) or isinstance(
        service.llm_interfaces["a"], FakeInner
    )
    assert isinstance(service.vlm_interfaces["v"], VLMAPIInterface) or isinstance(
        service.vlm_interfaces["v"], FakeVLMInner
    )


@pytest.mark.asyncio
@pytest.mark.parametrize("outcome", ["ok", "disconnect", "disabled", "background"])
async def test_explicit_owner_controls_connection_fallback_and_usage(monkeypatch, outcome):
    owner, other, replacement = FakeWebSocket(), FakeWebSocket(), FakeWebSocket()
    stream = FakeStream(owner, {"types": [] if outcome == "disabled" else ["main_chat"]})
    stranger = FakeStream(other, {"types": ["main_chat"]})
    executor = ClientLLMExecutor(timeout_seconds=2)
    executor.bind(lambda uid: (stream if uid == "u1" else stranger).ws_connection)
    records = []
    monkeypatch.setattr(
        "src.infrastructure.models.llm.module.get_observability_service",
        lambda: SimpleNamespace(record_llm_call=lambda **row: records.append(row)),
    )
    inner = FakeInner()
    module = LLMModule(
        "reply",
        {"name": "x", "client_model_type": "main_chat"},
        FakePromptTemplate(),
        inner,
        client_llm_executor=executor,
    )
    call = ModelCall.server("req", "u1") if outcome == "background" else ModelCall.chat("req", "u1")
    with trace_context_scope(trace_id="wrong", user_id="u2"):
        tasks = [
            asyncio.create_task(module.generate_response(call=call, character_name="天依", input_text=str(i)))
            for i in range(2)
        ]
        await asyncio.sleep(0)
        if outcome in ("ok", "disconnect"):
            requests = [item["payload"] for item in owner.sent_events]
            assert len({item["request_id"] for item in requests}) == 2
            assert all(not {"user_id", "trace_id", "allow_client"}.intersection(item) for item in requests)
            if outcome == "disconnect":
                old = stream.ws_connection
                stream.reconnect(replacement, {"types": ["main_chat"]})
                executor.clear_user("u1", old)
            else:
                for i in (1, 0):
                    packet = {
                        "request_id": requests[i]["request_id"],
                        "content": str(i),
                        "usage": {"total_tokens": i + 1},
                    }
                    executor.on_llm_response(packet, connection=stream.ws_connection)
        else:
            assert not owner.sent_events
        answers = await asyncio.gather(*tasks)
    assert not other.sent_events and not replacement.sent_events
    assert len(records) == 2
    assert all((r["trace_id"], r["user_id"]) == (call.trace_id, "u1") for r in records)
    if outcome == "ok":
        assert answers == ["0", "1"] and inner.calls == 0
        assert sorted(r["total_tokens"] for r in records) == [1, 2]
        assert all(r["interface_name"] == "client" for r in records)
    else:
        assert answers == ["inner-answer"] * 2 and inner.calls == 2
        assert all(r["metadata"]["execution"] == "server" for r in records)
        assert all(bool(r["metadata"].get("client_fallback")) == (outcome == "disconnect") for r in records)
        assert all(r["metadata"]["reported_usage"]["total_tokens"] is None for r in records)


@pytest.mark.parametrize("online", [False, True])
def test_citywalk_ignores_observation_owner_and_groups_one_walk(monkeypatch, online):
    records = []
    monkeypatch.setattr(
        "src.infrastructure.models.llm.module.get_observability_service",
        lambda: SimpleNamespace(record_llm_call=lambda **row: records.append(row)),
    )
    executor = FakeDelegateExecutor()
    inner = FakeInner()
    model = LLMModule(
        "walk",
        {"name": "x", "client_model_type": "main_chat"},
        FakePromptTemplate(),
        inner,
        client_llm_executor=executor if online else None,
    )
    modules = CitywalkLLMModules(json_module=model)
    with trace_context_scope(trace_id="chat:old", user_id="u1"):
        walk = modules.new_session()
        for session in (walk, walk, modules.new_session()):
            assert session.generate_text(system_prompt="漫步", user_prompt="公园") == "inner-answer"
    assert not executor.calls and inner.calls == 3
    assert all(r["user_id"] is None and r["trace_id"].startswith("task:") for r in records)
    assert records[0]["trace_id"] == records[1]["trace_id"] != records[2]["trace_id"]
