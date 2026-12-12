"""使用真实 WebSocket 适配器与聊天 Stage，模拟客户端收发、角色和外部存储。"""

import asyncio
import json
from contextlib import asynccontextmanager
from types import SimpleNamespace
from unittest.mock import AsyncMock
from uuid import uuid4

import pytest

import src.domain.agent as d
from src.adapter.websocket.chat import WebSocketAdapter
from src.domain.stage.lifecycle import StageEndReason
from src.stage import ChatStage
from tests.integration.stage.test_chat_stage import RecordingAgent, StageContextFactory, ending_plan, plan, report


@asynccontextmanager
async def chat(*, segments=1, audio=True, negotiated=True, timeout=5.0, failed=False):
    due = asyncio.Event()

    async def handle(request, sink):
        if isinstance(request.stimulus, d.InteractionEnding):
            return await ending_plan(request, sink)
        if isinstance(request.stimulus, d.ProactiveSpeechDue):
            due.set()
        if not isinstance(request.stimulus, d.InteractionDeadline):
            return report(request)
        plans = [plan(request, ordinal=i) for i in range(segments)]
        for item in plans:
            await sink.emit(item)
        ids = [s.stimulus_id for s in request.interaction.pending_stimuli]
        return report(request, consumed=ids, plans=[item.plan_id for item in plans])

    async def realize(value, context, sink):
        if isinstance(value.actions[0], d.Say):
            fields = dict(
                interaction_id=context.interaction_id,
                execution_id=context.execution_id,
                action_id=value.actions[0].action_id,
                delivery=d.OutputDelivery.CONVERSATION,
                message_id=str(uuid4()),
            )
            await sink.emit(d.TextFinalOutput(**fields, sequence_no=0, text="你好"))
            if audio:
                await sink.emit(
                    d.AudioChunkOutput(**fields, sequence_no=1, data=b"wav", framing=d.AudioFraming.COMPLETE_FILE)
                )
            await sink.emit(
                d.MessageEndOutput(
                    **fields,
                    sequence_no=2 if audio else 1,
                    status=d.MessageEndStatus.FAILED if failed else d.MessageEndStatus.COMPLETED,
                    error_code=d.AudioErrorCode.EMPTY_AUDIO if failed else None,
                )
            )
        return SimpleNamespace(status=d.ExecutionStatus.COMPLETED, error_code=None)

    adapter = WebSocketAdapter()
    stage = await ChatStage.create(
        user_id="user",
        character_id="luotianyi",
        agent=RecordingAgent(handle, realize),
        output_sink=adapter.output_sink,
        config={"response_wait": 0.005, "proactive_idle_seconds": 0.1, "playback_ack_timeout": timeout},
        context_factory=StageContextFactory(),
    )
    adapter.initialize(SimpleNamespace(try_to_get_stage=AsyncMock(return_value=stage), disconnect=AsyncMock()))
    try:
        conn = await adapter.open(
            user_id="user", connection_id=object(), capabilities=frozenset({"chat_playback_v1"} if negotiated else ())
        )
        yield adapter, conn, due
    finally:
        await stage.terminate(StageEndReason.SHUTDOWN)
        await adapter.close()


async def ask(adapter, conn):
    await adapter.receive(
        conn, json.dumps({"type": "user_text", "client_msg_id": str(uuid4()), "payload": {"message": "你好"}})
    )


async def feedback(adapter, conn, identity, status="completed"):
    await adapter.receive(conn, json.dumps({"type": "playback." + status, "payload": {"message_id": identity}}))


async def terminal(adapter, conn, *, early=False, required=True):
    while True:
        delivery = await asyncio.wait_for(adapter.next_output(conn), 1)
        packet = json.loads(delivery.message)
        payload = packet["payload"]
        if packet["type"] == "agent_message" and payload["is_final_package"]:
            assert payload.get("playback_required", False) is required
            if early:
                # 接收任务可能先于发送成功通知恢复执行。
                await feedback(adapter, conn, payload["uuid"])
            adapter.complete_output(conn, delivery.delivery_id)
            return payload["uuid"]
        assert "playback_required" not in payload
        adapter.complete_output(conn, delivery.delivery_id)


async def test_playback_needs_every_segment_and_full_silence_even_with_immediate_client_feedback():
    async with chat(segments=2) as (adapter, conn, due):
        await ask(adapter, conn)
        first = await terminal(adapter, conn, early=True)
        last = await terminal(adapter, conn)
        await feedback(adapter, conn, first, "stopped")  # 重复且与首次相反的回执不能推翻已确认状态。
        await feedback(adapter, conn, str(uuid4()))
        await asyncio.sleep(0.2)
        assert not due.is_set()
        await feedback(adapter, conn, last)
        await asyncio.sleep(0.04)
        assert not due.is_set()
        await asyncio.wait_for(due.wait(), 1)


@pytest.mark.parametrize("audio,negotiated", [(False, True), (True, False)])
async def test_text_or_legacy_client_does_not_wait_for_playback(audio, negotiated):
    async with chat(audio=audio, negotiated=negotiated) as (adapter, conn, due):
        await ask(adapter, conn)
        await terminal(adapter, conn, required=False)
        await asyncio.wait_for(due.wait(), 1)


async def test_failed_audio_cannot_be_confirmed_as_played():
    async with chat(audio=False, failed=True) as (adapter, conn, due):
        await ask(adapter, conn)
        failed = await terminal(adapter, conn, required=False)
        await feedback(adapter, conn, failed)
        await asyncio.sleep(0.2)
        assert not due.is_set()


@pytest.mark.parametrize("result", ["stopped", "timeout", "superseded", "disconnected"])
async def test_lost_or_late_feedback_does_not_block_user_input_or_start_stale_speech(result):
    async with chat(timeout=0.1 if result == "timeout" else 5.0) as (adapter, conn, due):
        await ask(adapter, conn)
        old = await terminal(adapter, conn)
        if result == "disconnected":
            await adapter.disconnect(conn)
            conn = await adapter.open(
                user_id="user", connection_id=object(), capabilities=frozenset({"chat_playback_v1"})
            )
        elif result == "stopped":
            await feedback(adapter, conn, old, "stopped")
        if result != "superseded":
            await asyncio.sleep(0.25)
            assert not due.is_set()
        await ask(adapter, conn)
        new = await terminal(adapter, conn)
        await feedback(adapter, conn, old)
        await feedback(adapter, conn, old, "stopped")
        if result != "timeout":
            await asyncio.sleep(0.15)
            assert not due.is_set()
        await feedback(adapter, conn, new, "skipped")
        await asyncio.wait_for(due.wait(), 1)
