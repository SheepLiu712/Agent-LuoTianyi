"""客户端模型分片在最终响应前到达，序号、归属和取消不会导致重播。"""

import asyncio
import json
from types import SimpleNamespace

import pytest

from src.adapter.websocket.chat._protocol_translate import update_model_types
from src.adapter.websocket.chat.client_model_executor import ClientLLMError, ClientLLMExecutor
from src.domain.model_call import ModelCall
from src.infrastructure.models.llm.module import LLMModule
from src.infrastructure.observability import trace_context_scope


class Connection:
    client_mode = {"types": ["main_chat"], "stream": True}

    def __init__(self):
        self.events = []
        self.requested = asyncio.Event()
        self.hold_first_send = False

    async def send(self, event):
        self.events.append(json.loads(event))
        self.requested.set()
        if self.hold_first_send and len(self.events) == 1:
            # 已入队但尚未收到网络发送确认。
            await asyncio.Event().wait()


@pytest.mark.asyncio
@pytest.mark.parametrize("role", ["user", "assistant"])
async def test_mixed_roles_require_messages_capability_and_preserve_order(monkeypatch, role):
    connection, executor, module = setup()
    records = []
    other = Connection()
    executor.bind(lambda uid: connection if uid == "u" else other)
    module.prompt_template.version = "V4.7.1"
    monkeypatch.setattr(
        "src.infrastructure.models.llm.module.get_observability_service",
        lambda: SimpleNamespace(record_llm_call=lambda **row: records.append(row)),
    )
    messages = [{"role": "system", "content": "固定人格"}, {"role": role, "content": "动态材料"}]
    with pytest.raises(ClientLLMError, match="更新客户端"):
        await module.generate_rendered(messages, call=ModelCall.chat("r", "u"))
    (notice,) = connection.events
    assert notice["type"] == "error" and notice["payload"]["code"] == "LLM_CLIENT_ERROR"
    assert "更新客户端" in notice["payload"]["message"] and "关闭" in notice["payload"]["message"]
    assert not other.events and [(r["user_id"], r["trace_id"]) for r in records] == [("u", "chat:r")]
    assert len(records) == 1 and not records[0]["success"]
    assert records[0]["metadata"]["version"] == "V4.7.1"
    connection.events.clear()
    connection.requested.clear()
    update_model_types(connection, {"llm_mode": {"types": ["main_chat"], "stream": True, "messages": True}})
    task = asyncio.create_task(module.generate_rendered(messages, call=ModelCall.chat("r", "u")))
    await asyncio.wait_for(connection.requested.wait(), 1)
    payload = connection.events[0]["payload"]
    assert "prompt" not in payload and payload["messages"] == messages
    request_id = payload["request_id"]
    executor.on_llm_response({"request_id": request_id, "sequence": 0, "delta": "好呀"}, connection=connection)
    executor.on_llm_response(
        {"request_id": request_id, "sequence": 1, "done": True, "content": "好呀"}, connection=connection
    )
    assert await task == "好呀"
    assert len(records) == 2 and records[1]["success"]
    assert all(row["model_name"] is None and row["metadata"]["execution"] == "client" for row in records)
    assert records[1]["metadata"]["cached_tokens"] is None


def setup():
    connection = Connection()
    executor = ClientLLMExecutor(timeout_seconds=2)
    executor.bind(lambda _: connection)
    interface = SimpleNamespace(default_parameters={}, get_interface_info=lambda: {"model": "unused"})
    module = LLMModule(
        "reply",
        {"client_model_type": "main_chat"},
        SimpleNamespace(render=lambda **_: "prompt"),
        interface,
        client_llm_executor=executor,
        stream=True,
    )
    return connection, executor, module


@pytest.mark.asyncio
@pytest.mark.parametrize("segmented", [False, True])
async def test_module_delivers_client_delta_before_final_and_keeps_usage(monkeypatch, segmented):
    connection, executor, module = setup()
    delivered, first = [], asyncio.Event()

    async def delta(text):
        delivered.append(text)
        first.set()

    if segmented:
        messages = [{"role": "system", "content": text} for text in ("固定人格", "动态材料\n保留换行")]
        task = asyncio.create_task(module.generate_rendered(messages, call=ModelCall.chat("r", "u"), on_delta=delta))
    else:
        task = asyncio.create_task(module.generate_response(call=ModelCall.chat("r", "u"), on_delta=delta))
    await asyncio.wait_for(connection.requested.wait(), 1)
    request = connection.events[0]["payload"]
    assert "messages" not in request
    assert request["prompt"] == ("固定人格\n\n动态材料\n保留换行" if segmented else "prompt")
    request_id = connection.events[0]["payload"]["request_id"]
    assert connection.events[0]["payload"]["stream"] is True
    executor.on_llm_response({"request_id": request_id, "sequence": 0, "delta": "旧连接"}, connection=object())
    executor.on_llm_response({"request_id": request_id, "sequence": 0, "delta": "第一句话。"}, connection=connection)
    await asyncio.wait_for(first.wait(), 1)
    assert delivered == ["第一句话。"]
    assert not task.done()
    executor.on_llm_response({"request_id": request_id, "sequence": 1, "delta": "第二句。"}, connection=connection)
    executor.on_llm_response(
        {
            "request_id": request_id,
            "sequence": 2,
            "done": True,
            "content": "第一句话。第二句。",
            "usage": {"total_tokens": 12},
        },
        connection=connection,
    )
    assert await task == "第一句话。第二句。"
    assert delivered == ["第一句话。", "第二句。"]
    assert module.recent_response["usage"] == {"total_tokens": 12}
    assert executor._pending == executor._streams == {}


@pytest.mark.asyncio
@pytest.mark.parametrize("failure", ["duplicate", "gap", "final_mismatch", "cancel", "disconnect"])
async def test_partial_client_stream_never_restarts_after_failure(failure):
    connection, executor, _ = setup()
    delivered, first = [], asyncio.Event()

    async def delta(text):
        delivered.append(text)
        first.set()

    task = asyncio.create_task(
        executor.delegate(
            call=ModelCall.chat("r", "u"),
            module="reply",
            model_type="main_chat",
            prompt="prompt",
            params={},
            stream=True,
            on_delta=delta,
        )
    )
    await connection.requested.wait()
    request_id = connection.events[0]["payload"]["request_id"]
    executor.on_llm_response({"request_id": request_id, "sequence": 0, "delta": "已经交付"}, connection=connection)
    await asyncio.wait_for(first.wait(), 1)
    if failure == "cancel":
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
    elif failure == "disconnect":
        executor.clear_user("u", connection)
        with pytest.raises(Exception, match="disconnected"):
            await task
    else:
        packet = {"request_id": request_id, "sequence": 0 if failure == "duplicate" else 2, "delta": "重复"}
        if failure == "final_mismatch":
            packet = {"request_id": request_id, "sequence": 1, "done": True, "content": "不同文本"}
        executor.on_llm_response(packet, connection=connection)
        with pytest.raises(ClientLLMError):
            await task
    assert delivered == ["已经交付"]
    assert len([event for event in connection.events if event["type"] == "llm_request"]) == 1
    assert executor._pending == executor._streams == {}
    if failure != "disconnect":
        assert connection.events[-1]["type"] == "llm_cancel"


@pytest.mark.asyncio
@pytest.mark.parametrize(
    ("raw", "code", "hint"),
    [
        ("LLM provider returned HTTP 401: secret", "HTTP_ERROR", "401"),
        ({"error": "HTTP_ERROR", "status": 429, "detail": "secret", "trace_id": "secret"}, "HTTP_ERROR", "429"),
        ("MODEL_BUSY", "MODEL_BUSY", "繁忙"),
        ("模型流意外断开", "TRUNCATED_STREAM", "中断"),
        ("secret", "UNKNOWN", "未知"),
    ],
)
async def test_stream_error_is_private_and_terminal(monkeypatch, raw, code, hint):
    connection, executor, module = setup()
    records = []
    other = Connection()
    executor.bind(lambda uid: connection if uid == "u" else other)
    monkeypatch.setattr(
        "src.infrastructure.models.llm.module.get_observability_service",
        lambda: SimpleNamespace(record_llm_call=lambda **row: records.append(row)),
    )
    with trace_context_scope(trace_id="wrong", user_id="other"):
        task = asyncio.create_task(module.generate_rendered("prompt", call=ModelCall.chat("r", "u")))
    await asyncio.wait_for(connection.requested.wait(), 1)
    request_id = connection.events[0]["payload"]["request_id"]
    packet = raw if isinstance(raw, dict) else {"error": raw}
    executor.on_llm_response({"request_id": request_id, **packet}, connection=connection)
    with pytest.raises(ClientLLMError) as caught:
        await task
    (notice,) = [event["payload"] for event in connection.events if event["type"] == "error"]
    assert hint in notice["message"] and "未改用" in notice["message"]
    (record,) = records
    assert not other.events and (record["user_id"], record["trace_id"]) == ("u", "chat:r")
    detail = json.loads(record["error_message"])
    assert detail["code"] == code and record["interface_name"] == "client" and not record["success"]
    if hint.isdigit():
        assert detail["status"] == int(hint)
    assert "secret" not in str((notice, record, str(caught.value)))


@pytest.mark.asyncio
@pytest.mark.parametrize("phase", ["sending", "before_first_delta", "after_first_delta"])
async def test_cancel_then_next_round_ignores_old_stream(phase):
    connection, executor, module = setup()
    connection.hold_first_send = phase == "sending"
    partial = phase == "after_first_delta"
    received, first = [], asyncio.Event()

    async def delta(text):
        received.append(text)
        first.set()

    async def start(request):
        connection.requested.clear()
        task = asyncio.create_task(
            module.generate_rendered("prompt", call=ModelCall.chat(request, "u"), on_delta=delta)
        )
        await asyncio.wait_for(connection.requested.wait(), 1)
        return task, connection.events[-1]["payload"]["request_id"]

    def reply(request_id, sequence, **packet):
        executor.on_llm_response({"request_id": request_id, "sequence": sequence, **packet}, connection=connection)

    old, previous = await start("old")
    if partial:
        reply(previous, 0, delta="前段")
        await asyncio.wait_for(first.wait(), 1)
    old.cancel()
    with pytest.raises(asyncio.CancelledError):
        await old
    assert connection.events[-1]["type"] == "llm_cancel"
    assert connection.events[-1]["payload"]["request_id"] == previous
    new, current = await start("new")
    assert current != previous
    reply(previous, int(partial), delta="迟到")
    reply(previous, int(partial) + 1, done=True, content="前段迟到" if partial else "迟到")
    reply(current, 0, delta="新回答")
    reply(current, 1, done=True, content="新回答")
    assert await new == "新回答"
    assert received == (["前段", "新回答"] if partial else ["新回答"])
