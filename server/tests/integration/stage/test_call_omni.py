"""可观察的实时通话行为：单会话、流式朗读、插话、工具与挂断全文。"""

import asyncio
import json
from dataclasses import replace
from datetime import datetime
from uuid import uuid4

import pytest
from sqlalchemy import delete, update
from support.aliyun_realtime_speech import FakeAliyunWebSocket
from support.call_memory import candidate
from support.call_omni import (
    Retrieval,
    _eventually,
    _receipt,
    call_setup,  # noqa: F401
    create_stage,
    factory,
    send_reply,
)
from support.context_support import make_context_factory
from support.proactive_clock import ProactiveClock
from support.stage_lifecycle import finish_call, wait_call_finished

import src.domain.agent as d
from src.agent.context import ConversationMode
from src.agent.facade import Agent
from src.agent.handlers.action.call_memory import LookupCallMemoryHandler
from src.agent.ledgers._execution_codec import ActionFact, decode_facts, encode_facts
from src.agent.memory._prepare import prepare
from src.agent.memory.contracts import ExcludedMemory, MemoryCandidates, SelectedMemories, SelectedMemory
from src.agent.processing.omni_background import CallSessionPrompt
from src.agent.skills.cognitive.call_settlement import render_call_turns
from src.agent.skills.contracts import CharacterNarrative
from src.agent.skills.memory_retrieval import MemoryRetrievalSkill
from src.domain import MemoryHit
from src.domain.call import CallEndReason, CallState
from src.domain.call.omni import (
    AudioFrame,
    InstructionText,
    MemoryLookupHit,
    MemoryLookupRequested,
    MemoryLookupResult,
    ReplyFinished,
    ReplySegment,
    ReplyStarted,
    SpeechStarted,
    SpeechStopped,
    TranscriptFinal,
)
from src.infrastructure.persistence.memory.schema import chunks, contents
from src.stage.call.call_stage import CallStage
from tests.integration.persistence.test_memory_v1_select import backend, database  # noqa: F401
from tests.integration.persistence.test_memory_v1_write import ACCESS, round_input


async def _open_owned_session(socket):
    """直接调用 Factory 的测试显式接管失败句柄，成功句柄由各用例 finally 关闭。"""
    owned = []
    deadline = asyncio.get_running_loop().time() + 10.0

    def remaining():
        seconds = deadline - asyncio.get_running_loop().time()
        if seconds <= 0:
            raise asyncio.TimeoutError
        return seconds

    try:
        return await factory(socket).open(
            uuid4(), "背景", remaining_setup_time=remaining, on_session_created=owned.append
        )
    except BaseException:
        for session in owned:
            await session.close()
        raise


@pytest.mark.asyncio
@pytest.mark.parametrize("found", [False, True], ids=["empty", "known_fact"])
async def test_memory_action_returns_typed_value_without_presentation_outputs(call_setup, found):
    hits = (MemoryHit("用户喜欢音乐", 1.0, "偏好", source_record_id="memory-1"),) if found else ()
    stage, _, _, _ = await create_stage(call_setup, retrieval=Retrieval(hits))

    class RejectPresentation:
        async def emit(self, output):
            pytest.fail("记忆查询只能返回行动结果，不能提交呈现输出")

    try:
        action = d.LookupCallMemory(
            action_id="lookup", response_id="model-response", tool_call_id="tool", query="用户偏好"
        )
        plan = d.ActionPlan(
            plan_id="lookup-plan",
            origin_request_id="request",
            plan_ordinal=0,
            target_character_id=stage.character_id,
            interaction_id=stage.interaction_id,
            basis_interaction_revision=stage._revision,
            source_stimulus_ids=("lookup-request",),
            actions=(action,),
        )
        report = await stage._agent.realize_action_plan(
            plan,
            d.ExecutionContext(
                execution_id="lookup-execution",
                interaction_id=stage.interaction_id,
                current_interaction_revision=stage._revision,
                cancellation=d.CancellationToken(),
                interaction_context=stage.context,
            ),
            RejectPresentation(),
        )
        assert report.status is d.ExecutionStatus.COMPLETED
        assert report.output_started is False
        expected = (MemoryLookupHit("memory-1", "用户喜欢音乐"),) if found else ()
        assert report.action_results[0].value == MemoryLookupResult(expected)
        facts = [ActionFact(started=True, result=report.action_results[0])]
        encoded = encode_facts(facts)
        assert set(json.loads(encoded)[0]["result"]["value"]) == {"hits", "error"}
        assert decode_facts(encoded, plan) == facts
    finally:
        await finish_call(stage)


@pytest.mark.asyncio
async def test_sessions_are_isolated_and_stream_before_generation_finishes():
    sockets = [FakeAliyunWebSocket(), FakeAliyunWebSocket()]
    sessions = [await _open_owned_session(s) for s in sockets]
    try:
        first, second = sessions
        config = sockets[0].sent[0]["session"]
        assert config["modalities"] == ["text"]
        assert config["input_audio_transcription"]["model"] == "qwen3-asr-flash-realtime"
        assert config["tools"][0]["function"]["parameters"]["required"] == ["query"]
        await first.push(AudioFrame(b"\0\0", "pcm_s16le", 16000, 1))
        assert not any(e["type"] == "input_audio_buffer.append" for e in sockets[1].sent)
        await first.push(InstructionText("opening", "opening"))
        await send_reply(sockets[0], text="你好。剩余", item_id=None, done=False)
        stream = first.events()
        assert await anext(stream) == ReplyStarted("r1", None)
        assert await anext(stream) == ReplySegment("r1", 0, "你好。")
        await first.interrupt("r1")
        await first.interrupt("r1")
        await sockets[0].server_event({"type": "response.done", "response": {"id": "r1", "status": "cancelled"}})
        assert await anext(stream) == ReplyFinished("r1")
        assert len([e for e in sockets[0].sent if e["type"] == "response.cancel"]) == 1
        await stream.aclose()
    finally:
        await asyncio.gather(*(s.close() for s in sessions))
        await sessions[0].close()
    assert all(s.closed for s in sockets)
    assert all(s._reader.done() for s in sessions)


@pytest.mark.asyncio
@pytest.mark.parametrize("result_before_done", [False, True])
async def test_memory_results_continue_once_after_tool_response_done(result_before_done):
    socket = FakeAliyunWebSocket()
    session = await _open_owned_session(socket)
    stream = session.events()
    try:
        await send_reply(socket, text="", item_id=None, done=False)
        assert isinstance(await anext(stream), ReplyStarted)
        await socket.server_event({"type": "response.function_call_arguments.delta", "delta": '{"query":'})
        await socket.server_event(
            {
                "type": "response.function_call_arguments.done",
                "response_id": "r1",
                "call_id": "tool1",
                "name": "lookup_call_memory",
                "arguments": '{"query":"旧事"}',
            }
        )
        assert await anext(stream) == MemoryLookupRequested("r1", "tool1", "旧事")
        if result_before_done:
            await session.submit_tool_result("tool1", MemoryLookupResult(()))
            assert not any(e["type"] == "response.create" for e in socket.sent)
        await socket.server_event({"type": "response.done", "response": {"id": "r1", "status": "completed"}})
        assert await anext(stream) == ReplyFinished("r1")
        await session.submit_tool_result("tool1", MemoryLookupResult(()))
        await session.submit_tool_result("tool1", MemoryLookupResult(()))
        assert len([e for e in socket.sent if e["type"] == "response.create"]) == 1
        assert len([e for e in socket.sent if e["type"] == "conversation.item.create"]) == 1
        await session.interrupt("r1")
        assert not any(e["type"] == "response.cancel" for e in socket.sent)
    finally:
        await stream.aclose()
        await session.close()


@pytest.mark.asyncio
async def test_late_tool_result_after_interrupt_does_not_continue():
    socket = FakeAliyunWebSocket()
    session = await _open_owned_session(socket)
    try:
        await send_reply(socket, text="", item_id=None)
        await socket.server_event(
            {
                "type": "response.function_call_arguments.done",
                "response_id": "r1",
                "call_id": "tool1",
                "name": "lookup_call_memory",
                "arguments": '{"query":"旧事"}',
            }
        )
        await _eventually(lambda: "tool1" in session._tools)
        await session.interrupt("r1")
        await session.submit_tool_result("tool1", MemoryLookupResult(()))
        assert not any(e["type"] in {"response.create", "response.cancel"} for e in socket.sent)
    finally:
        await session.close()


@pytest.mark.asyncio
async def test_next_segment_is_sent_before_playback_completion_and_both_streams_can_be_stopped(call_setup):
    stage, socket, transport, _ = await create_stage(call_setup)
    first, second = "r1-segment-0", "r1-segment-1"

    def packets():
        return [
            item
            for item in transport.items
            if isinstance(item, tuple) and item[0] == "pcm" and item[1] in (first, second)
        ]

    try:
        await send_reply(socket, done=False)
        # 客户端尚未确认第一句播完，模型也尚未报告生成结束。
        await _eventually(lambda: any(packet[1] == second for packet in packets()))
        audio = packets()
        assert [packet[1] for packet in audio] == [first, second]
        assert audio[0][-1] and audio[1][3]  # 第一条流已发尾包，第二条已有非空 PCM
        await socket.server_event({"type": "input_audio_buffer.speech_started", "item_id": "interrupt"})
        for _, response, stream, _, _ in audio:
            await _eventually(lambda: ("stop", response, (stream,)) in transport.items)
            assert stage.playback_stopped(response, stream)
        assert [
            item[1]
            for item in transport.items
            if isinstance(item, tuple) and item[0] == "stop" and item[1] in (first, second)
        ] == [second, first]
        await socket.server_event({"type": "response.text.delta", "response_id": "r1", "delta": "过期。"})
        await socket.server_event({"type": "response.done", "response": {"id": "r1", "status": "cancelled"}})
        snapshot = await finish_call(stage)
        assert not any(segment.response_id == "r1" for segment in snapshot.confirmed_segments)
        assert not any(isinstance(item, tuple) and item[:2] == ("pcm", "r1-segment-2") for item in transport.items)
    finally:
        await finish_call(stage)


@pytest.mark.asyncio
async def test_new_model_reply_waits_for_previous_reply_playback(call_setup):
    stage, socket, transport, _ = await create_stage(call_setup)

    def pcm(response):
        return [item for item in transport.items if isinstance(item, tuple) and item[:2] == ("pcm", response)]

    try:
        await send_reply(socket, response_id="one", text="第一条。")
        await _eventually(lambda: pcm("one-segment-0"))
        await send_reply(socket, response_id="two", text="另一条。", item_id=None)
        await _eventually(lambda: "two-segment-0" in stage._responses)
        assert not pcm("two-segment-0")
        stage.playback_completed("one-segment-0", pcm("one-segment-0")[0][2])
        await _eventually(lambda: pcm("two-segment-0"))
    finally:
        await finish_call(stage)


@pytest.mark.asyncio
async def test_reply_before_transcript_plays_once_and_summary_contains_only_confirmed_segments(call_setup):
    stage, socket, transport, _ = await create_stage(call_setup)
    try:
        await send_reply(socket, done=False)
        await _eventually(
            lambda: "r1-segment-0" in stage._responses and stage._responses["r1-segment-0"].stream_id is not None
        )
        assert not stage._turns[1].semantic
        first = stage._responses["r1-segment-0"]
        stage.playback_completed("r1-segment-0", first.stream_id)
        await stage._drain_facts()
        await socket.server_event(
            {
                "type": "conversation.item.input_audio_transcription.completed",
                "item_id": "u1",
                "transcript": "我今天很开心",
            }
        )
        await _eventually(lambda: stage._turns[1].semantic == "我今天很开心")
        await socket.server_event({"type": "input_audio_buffer.speech_started", "item_id": "u2"})
        await _eventually(lambda: "r1" in stage._cancelled_replies)
        await socket.server_event({"type": "response.text.delta", "response_id": "r1", "delta": "取消后不该播放。"})
        snapshot = await finish_call(stage)
        full = "\n".join(render_call_turns(snapshot))
        assert "你好。" in full and "我今天很开心" in full and "第一句。" in full
        assert "第二句。" not in full and "取消后" not in full
        assert len([x for x in snapshot.confirmed_segments if x.response_id == "r1"]) == 1
        assert not stage.tasks and socket.closed
    finally:
        await finish_call(stage)


@pytest.mark.asyncio
@pytest.mark.parametrize("hits", [(), (MemoryHit("用户喜欢小笼包", 1.0, "偏好", source_record_id="m1"),)])
async def test_authorized_tool_returns_all_hits_and_audio_continues(call_setup, hits):
    stage, socket, _, retrieval = await create_stage(call_setup, retrieval=Retrieval(hits, block=True))
    try:
        await send_reply(socket, response_id="tool-response", text="", done=False)
        await socket.server_event(
            {
                "type": "response.function_call_arguments.done",
                "response_id": "tool-response",
                "call_id": "tool1",
                "name": "lookup_call_memory",
                "arguments": '{"query":"用户偏好"}',
            }
        )
        await asyncio.wait_for(retrieval.started.wait(), 1)
        payload = b"\0\0"
        assert stage.accept_pcm(_receipt(stage.call_id, 1, payload), payload)
        await _eventually(lambda: any(e["type"] == "input_audio_buffer.append" for e in socket.sent))
        assert retrieval.invocation.user_id == "user" and retrieval.invocation.character_id == "luotianyi"
        await socket.server_event({"type": "response.done", "response": {"id": "tool-response", "status": "completed"}})
        retrieval.gate.set()
        await _eventually(lambda: "tool1" in stage._tool_results)
        assert len(stage.context.call_memory.snapshot()) == len(hits)
        results = [e for e in socket.sent if e.get("item", {}).get("type") == "function_call_output"]
        assert len(results) == 1
        assert len([e for e in socket.sent if e["type"] == "response.create"]) == 2  # opening + tool continuation
    finally:
        await finish_call(stage)


@pytest.mark.asyncio
@pytest.mark.parametrize(
    ("source_truncated", "budget_omitted", "has_hit"),
    [(False, False, False), (False, True, False), (True, False, False), (True, False, True)],
    ids=["empty", "budget-empty", "truncated-empty", "partial-hit"],
)
async def test_memory_tool_output_reports_capacity_limits(call_setup, source_truncated, budget_omitted, has_hit):
    item = candidate("memory-1", "用户喜欢", truncated=has_hit)

    class LimitedRetrieval(Retrieval):
        async def search_memory(self, invocation, *, query, max_candidates, association):
            return MemoryCandidates(
                (item,) if has_hit or budget_omitted else (),
                source_truncated,
                ("token_limit",) if source_truncated else (),
            )

        async def select_memory(self, invocation, batches, context, budget):
            return SelectedMemories(
                (SelectedMemory(item.object, item.materials, True),) if has_hit else (),
                (ExcludedMemory(item.materials[0].content_ref, "budget"),) if budget_omitted else (),
                1 if has_hit else 0,
                batches[0].truncated,
            )

    stage, socket, _, _ = await create_stage(call_setup, retrieval=LimitedRetrieval())

    def outputs():
        return [
            event["item"]["output"]
            for event in socket.sent
            if event.get("item", {}).get("type") == "function_call_output"
        ]

    try:
        await send_reply(socket, response_id="lookup", text="", done=False)
        await socket.server_event(
            {
                "type": "response.function_call_arguments.done",
                "response_id": "lookup",
                "call_id": "limited-tool",
                "name": "lookup_call_memory",
                "arguments": '{"query":"用户偏好"}',
            }
        )
        await socket.server_event({"type": "response.done", "response": {"id": "lookup", "status": "completed"}})
        await _eventually(outputs)
        [output] = outputs()
        assert json.loads(output) == {
            "hits": [{"memory_id": "memory-1", "content": "用户喜欢"}] if has_hit else [],
            "error": None,
            "source_truncated": source_truncated,
            "budget_omitted": budget_omitted,
        }
    finally:
        await finish_call(stage)


@pytest.mark.asyncio
async def test_hangup_does_not_wait_for_memory_query(call_setup):
    stage, socket, _, retrieval = await create_stage(call_setup, retrieval=Retrieval(block=True))
    await send_reply(socket, text="", done=False)
    await socket.server_event(
        {
            "type": "response.function_call_arguments.done",
            "response_id": "r1",
            "call_id": "tool1",
            "name": "lookup_call_memory",
            "arguments": '{"query":"旧事"}',
        }
    )
    await asyncio.wait_for(retrieval.started.wait(), 1)
    await asyncio.wait_for(finish_call(stage), 1)
    assert socket.closed and not stage.tasks
    assert not any(e.get("item", {}).get("type") == "function_call_output" for e in socket.sent)


@pytest.mark.asyncio
async def test_provider_failure_ends_call_and_releases_session(call_setup):
    stage, socket, _, _ = await create_stage(call_setup)
    await socket.abnormal_close()
    snapshot = await asyncio.wait_for(wait_call_finished(stage), 1)
    assert snapshot.terminal.end_reason is CallEndReason.PROVIDER_FAILED
    assert socket.closed and not stage.tasks


@pytest.mark.asyncio
async def test_hard_time_limit_and_warning_stay_stage_owned(call_setup):
    stage, socket, transport, _ = await create_stage(
        call_setup, config={"time_limit_seconds": 2, "time_limit_warning_seconds": 1}
    )
    _, _, _, clock = call_setup
    clock.advance(1)
    stage._time_limit_changed.set()
    await _eventually(lambda: len([i for i in transport.items if isinstance(i, tuple) and i[0] == "start"]) == 2)
    clock.advance(1)
    stage._time_limit_changed.set()
    snapshot = await asyncio.wait_for(wait_call_finished(stage), 1)
    assert snapshot.terminal.end_reason is CallEndReason.TIME_LIMIT
    assert socket.closed and not stage.tasks


@pytest.mark.asyncio
async def test_decline_closes_without_opening_or_user_history(call_setup):
    stage, socket, _, _ = await create_stage(call_setup, accept=False)
    await finish_call(stage)
    assert stage.snapshot.completed_turns == ()
    assert not any(e["type"] == "response.create" for e in socket.sent)
    assert socket.closed and not stage.tasks


@pytest.mark.asyncio
async def test_lookup_failure_is_reported_and_releases_wait_without_ending_call(call_setup):
    class BrokenRetrieval(Retrieval):
        async def search_memory(self, invocation, *, query, max_candidates, association):
            raise RuntimeError("查询失败")

    stage, socket, _, _ = await create_stage(call_setup, retrieval=BrokenRetrieval())
    try:
        await send_reply(socket, response_id="broken", text="", done=False)
        await socket.server_event(
            {
                "type": "response.function_call_arguments.done",
                "response_id": "broken",
                "call_id": "failed-tool",
                "name": "lookup_call_memory",
                "arguments": '{"query":"旧事"}',
            }
        )
        await socket.server_event({"type": "response.done", "response": {"id": "broken", "status": "completed"}})
        await _eventually(lambda: "failed-tool" in stage._tool_results)
        assert stage.state is CallState.ACTIVE and not stage.termination_requested
        results = [e["item"]["output"] for e in socket.sent if e.get("item", {}).get("type") == "function_call_output"]
        assert len(results) == 1 and '"error": "lookup_failed"' in results[0]
        assert stage.context.call_memory.snapshot() == ()
        await send_reply(socket, response_id="continued", text="暂时没有查到，我们先聊聊现在吧。", item_id=None)
        await _eventually(lambda: "continued-segment-0" in stage._responses)
    finally:
        await finish_call(stage)


@pytest.mark.asyncio
async def test_pending_tool_continuation_inherits_interruption_before_response_id_arrives():
    socket = FakeAliyunWebSocket()
    session = await _open_owned_session(socket)
    try:
        await send_reply(socket, text="", done=False)
        await socket.server_event(
            {
                "type": "response.function_call_arguments.done",
                "response_id": "r1",
                "call_id": "tool1",
                "name": "lookup_call_memory",
                "arguments": '{"query":"旧事"}',
            }
        )
        await socket.server_event({"type": "response.done", "response": {"id": "r1", "status": "completed"}})
        await _eventually(lambda: "tool1" in session._tools)
        await session.submit_tool_result("tool1", MemoryLookupResult(()))
        await session.interrupt("r1")
        await socket.server_event({"type": "input_audio_buffer.speech_started", "item_id": "u2"})
        await socket.server_event({"type": "response.created", "response": {"id": "late"}})
        await socket.server_event({"type": "response.text.delta", "response_id": "late", "delta": "过期续答。"})
        await _eventually(lambda: "late" in session._replies)
        assert session._replies["late"].cancelled
        assert not any(isinstance(e, ReplySegment) and e.response_id == "late" for e in session._events._queue)
    finally:
        await session.close()


@pytest.mark.asyncio
async def test_late_transcripts_follow_input_order_and_do_not_trigger_extra_reply(call_setup):
    from src.domain.call.omni import SpeechStarted, SpeechStopped

    stage, socket, _, _ = await create_stage(call_setup)
    try:
        for item in ("one", "two"):
            await stage._on_omni_event(SpeechStarted(item))
            await stage._on_omni_event(SpeechStopped(item))
        await stage._on_omni_event(TranscriptFinal("two", "第二句话"))
        await stage._on_omni_event(TranscriptFinal("one", "第一句话"))
        await stage._on_omni_event(TranscriptFinal("one", "第一句话"))
        snapshot = await finish_call(stage)
        assert [turn.user_semantic for turn in snapshot.completed_turns] == ["第一句话", "第二句话"]
        assert len([e for e in socket.sent if e["type"] == "response.create"]) == 1
        assert stage._finalization_error is None
        assert stage._test_summary.materials[0].final_snapshot is snapshot
    finally:
        await finish_call(stage)


async def _sent_segment(transport, response_id, index=0):
    def finals():
        return [
            packet[1:3]
            for packet in transport.items
            if isinstance(packet, tuple) and packet[:2] == ("pcm", f"{response_id}-segment-{index}") and packet[-1]
        ]

    await _eventually(finals)
    return finals()[0]


@pytest.mark.asyncio
async def test_resume_before_last_playback_keeps_waiting_for_the_client(call_setup):  # noqa: F811
    stage, socket, transport, _ = await create_stage(call_setup, config={"proactive_idle_seconds": 0.1})
    try:
        await send_reply(socket, response_id="resume", text="等我说完。")
        stream = await _sent_segment(transport, "resume")
        await stage._on_omni_event(TranscriptFinal("u1", "你在说什么？"))
        await stage.disconnect()
        assert await stage.resume()
        await asyncio.sleep(0.2)
        assert sum(e["type"] == "response.create" for e in socket.sent) == 1
        stage.playback_completed(*stream)
        await _eventually(lambda: sum(e["type"] == "response.create" for e in socket.sent) == 2)
    finally:
        await finish_call(stage)


@pytest.mark.asyncio
@pytest.mark.parametrize("old_stop_first", [True, False])
async def test_interrupted_turn_stop_preserves_new_playback_in_either_order(call_setup, old_stop_first):  # noqa: F811
    stage, socket, transport, _ = await create_stage(call_setup, config={"proactive_idle_seconds": 0.1})

    def requests():
        return sum(event["type"] == "response.create" for event in socket.sent)

    try:
        await send_reply(socket, response_id="old", text="第一轮。", item_id="one")
        old = await _sent_segment(transport, "old")
        await stage._on_omni_event(TranscriptFinal("one", "之前的问题。"))
        await send_reply(socket, response_id="new", text="第二轮。", item_id="two")
        new = await _sent_segment(transport, "new")
        await stage._on_omni_event(TranscriptFinal("two", "换个话题。"))

        if old_stop_first:
            stage.playback_stopped(*old)
        else:
            stage.playback_completed(*new)
        await asyncio.sleep(0.2)
        assert requests() == 1  # 仅开场白，旧轮停播和新轮播完都确认后才允许计时。

        if old_stop_first:
            stage.playback_completed(*new)
        else:
            stage.playback_stopped(*old)
        assert stage.playback_completed(*old).duplicate
        await _eventually(lambda: requests() == 2)
    finally:
        await finish_call(stage)


@pytest.mark.asyncio
async def test_stopped_last_segment_and_late_completion_cannot_arm_silence(call_setup):  # noqa: F811
    stage, socket, transport, _ = await create_stage(call_setup, config={"proactive_idle_seconds": 0.1})
    try:
        await send_reply(socket, response_id="interrupted")
        last = await _sent_segment(transport, "interrupted", 1)
        stage.playback_completed(*await _sent_segment(transport, "interrupted"))
        await stage._on_omni_event(TranscriptFinal("u1", "再讲讲。"))
        await stage._on_omni_event(SpeechStarted("noise"))
        await stage._on_omni_event(SpeechStopped("noise"))
        await stage._on_omni_event(TranscriptFinal("noise", ""))
        assert stage.playback_stopped(*last)
        assert stage.playback_completed(*last).duplicate
        await asyncio.sleep(0.2)
        assert sum(e["type"] == "response.create" for e in socket.sent) == 1
    finally:
        await finish_call(stage)


@pytest.mark.asyncio
async def test_silence_emits_once_after_generation_and_playback(call_setup, monkeypatch):  # noqa: F811
    received = []
    monkeypatch.setattr(CallStage, "_on_speech_due", lambda self, stimulus: received.append(stimulus))
    stage, socket, transport, _ = await create_stage(call_setup, config={"proactive_idle_seconds": 0.03})
    try:
        await _eventually(lambda: len(received) == 1)
        await stage._on_omni_event(TranscriptFinal("new-user", "你好"))
        await send_reply(socket, response_id="next", text="继续说。", item_id=None, done=False)
        stage.playback_completed(*await _sent_segment(transport, "next"))
        await asyncio.sleep(0.05)
        assert len(received) == 1
        await socket.server_event({"type": "response.done", "response": {"id": "next", "status": "completed"}})
        await _eventually(lambda: len(received) == 2)
        await asyncio.sleep(0.08)
        assert len(received) == 2
    finally:
        await finish_call(stage)


@pytest.mark.asyncio
@pytest.mark.parametrize("already_spoken", [False, True])
async def test_empty_transcript_resumes_only_an_unused_proactive_opportunity(call_setup, monkeypatch, already_spoken):
    received = []
    monkeypatch.setattr(CallStage, "_on_speech_due", lambda self, stimulus: received.append(stimulus))
    stage, socket, _, _ = await create_stage(call_setup, config={"proactive_idle_seconds": 0.05})
    try:
        if already_spoken:
            await _eventually(lambda: len(received) == 1)
        else:
            await _eventually(lambda: stage._proactive_timer.running)
        await stage._on_omni_event(SpeechStarted("noise"))
        await stage._on_omni_event(SpeechStopped("noise"))
        await asyncio.sleep(0.08)
        assert len(received) == int(already_spoken)
        await stage._on_omni_event(TranscriptFinal("noise", ""))
        await asyncio.sleep(0.12)
        assert len(received) == 1
    finally:
        await finish_call(stage)


@pytest.mark.asyncio
@pytest.mark.parametrize("order", [("one", "two"), ("two", "one")])
async def test_final_transcript_order_preserves_latest_completed_reply_timer(call_setup, monkeypatch, order):
    received = []
    monkeypatch.setattr(CallStage, "_on_speech_due", lambda self, stimulus: received.append(stimulus))
    stage, socket, transport, _ = await create_stage(call_setup, config={"proactive_idle_seconds": 0.05})
    try:
        await send_reply(socket, response_id="first", text="第一轮。", item_id="one")
        await _eventually(lambda: 1 in stage._proactive_realized_turns)
        stage.playback_completed(*await _sent_segment(transport, "first"))
        await send_reply(socket, response_id="second", text="第二轮。", item_id="two")
        await _eventually(lambda: 2 in stage._proactive_realized_turns)
        stage.playback_completed(*await _sent_segment(transport, "second"))
        await stage._on_omni_event(TranscriptFinal(order[0], "有效话语"))
        await asyncio.sleep(0.08)
        assert not received
        await stage._on_omni_event(TranscriptFinal(order[1], "有效话语"))
        await _eventually(lambda: len(received) == 1)
        await asyncio.sleep(0.12)
        assert len(received) == 1
    finally:
        await finish_call(stage)


@pytest.mark.asyncio
@pytest.mark.parametrize("noise_final_first", [False, True])
async def test_late_valid_transcript_with_later_empty_activity(call_setup, monkeypatch, noise_final_first):
    received = []
    monkeypatch.setattr(CallStage, "_on_speech_due", lambda self, stimulus: received.append(stimulus))
    stage, socket, transport, _ = await create_stage(call_setup, config={"proactive_idle_seconds": 0.05})
    try:
        await send_reply(socket, response_id="first", text="第一轮。", item_id="one")
        await _eventually(lambda: 1 in stage._proactive_realized_turns)
        stage.playback_completed(*await _sent_segment(transport, "first"))
        await stage._on_omni_event(SpeechStarted("noise"))
        await stage._on_omni_event(SpeechStopped("noise"))
        events = [TranscriptFinal("one", "有效话语"), TranscriptFinal("noise", "")]
        if noise_final_first:
            events.reverse()
        await stage._on_omni_event(events[0])
        await asyncio.sleep(0.08)
        assert not received
        await stage._on_omni_event(events[1])
        await _eventually(lambda: len(received) == 1)
        await asyncio.sleep(0.12)
        assert len(received) == 1
    finally:
        await finish_call(stage)


@pytest.mark.asyncio
async def test_proactive_waits_for_pending_tool_result(call_setup, monkeypatch):
    received = []
    monkeypatch.setattr(CallStage, "_on_speech_due", lambda self, stimulus: received.append(stimulus))
    retrieval = Retrieval(block=True)
    stage, socket, transport, _ = await create_stage(
        call_setup, retrieval=retrieval, config={"proactive_idle_seconds": 0.05}
    )
    try:
        await send_reply(socket, response_id="lookup", text="我想想。", item_id=None, done=False)
        await socket.server_event(
            {
                "type": "response.function_call_arguments.done",
                "response_id": "lookup",
                "call_id": "pending",
                "name": "lookup_call_memory",
                "arguments": '{"query":"旧事"}',
            }
        )
        await asyncio.wait_for(retrieval.started.wait(), 1)
        stage.playback_completed(*await _sent_segment(transport, "lookup"))
        await socket.server_event({"type": "response.done", "response": {"id": "lookup", "status": "completed"}})
        await asyncio.sleep(0.12)
        assert not received
        assert len([e for e in socket.sent if e["type"] == "response.create"]) == 1
        retrieval.gate.set()
        await _eventually(lambda: len(received) == 1)
        assert any(e["type"] == "conversation.item.create" for e in socket.sent)
    finally:
        retrieval.gate.set()
        await finish_call(stage)


@pytest.mark.asyncio
async def test_streamed_tone_tags_are_not_spoken_and_survive_delta_boundaries():
    socket = FakeAliyunWebSocket()
    session = await _open_owned_session(socket)
    try:
        await socket.server_event({"type": "response.created", "response": {"id": "tones"}})
        for delta in ("[温", "柔]别着急。", "我在听。\n[欣", "喜]太好了", "！[中性]再见"):
            await socket.server_event({"type": "response.text.delta", "response_id": "tones", "delta": delta})
        await socket.server_event({"type": "response.done", "response": {"id": "tones", "status": "completed"}})
        segments = []
        async for event in session.events():
            if isinstance(event, ReplySegment):
                segments.append(event)
            if isinstance(event, ReplyFinished):
                break
        assert [(e.segment_index, e.text, e.tone) for e in segments] == [
            (0, "别着急。", "温柔"),
            (1, "我在听。", "温柔"),
            (2, "太好了！", "欣喜"),
            (3, "再见", "中性"),
        ]
    finally:
        await session.close()


@pytest.mark.asyncio
async def test_endpoint_estimate_ignores_silence_and_audio_after_reported_end(monkeypatch):
    from src.domain.call.omni import SpeechStarted, SpeechStopped
    from src.infrastructure.models.realtime_speech import omni

    events = []
    monkeypatch.setattr(omni, "call_latency", lambda name, *args, **fields: events.append(name))
    socket = FakeAliyunWebSocket()
    session = await _open_owned_session(socket)
    try:
        for ms, value in enumerate([0, 1000, 0, 1000], 1):
            pcm = value.to_bytes(2, "little", signed=True) * 160
            await session.push(AudioFrame(pcm, "pcm_s16le", 16000, 1, ingress_ns=ms * 10_000_000))
        await socket.server_event({"type": "input_audio_buffer.speech_started", "item_id": "a", "audio_start_ms": 0})
        await socket.server_event({"type": "input_audio_buffer.speech_stopped", "item_id": "a", "audio_end_ms": 30})
        stream = session.events()
        assert await anext(stream) == SpeechStarted("a")
        assert await anext(stream) == SpeechStopped("a", 20_000_000)
        await socket.server_event({"type": "response.created", "response": {"id": "r"}})
        for part in ("", "第", "一句。"):
            await socket.server_event({"type": "response.text.delta", "response_id": "r", "delta": part})
        assert await anext(stream) == ReplyStarted("r", "a")
        assert (await anext(stream)).text == "第一句。"
        assert events.count("reply.first_text_delta") == 1
        await stream.aclose()
    finally:
        await session.close()


@pytest.mark.asyncio
@pytest.mark.parametrize("status", ["completed", "cancelled"])
async def test_anonymous_empty_done_keeps_next_spoken_turn_usable(status):
    from src.domain.call.omni import SpeechStopped

    socket = FakeAliyunWebSocket()
    session = await _open_owned_session(socket)
    try:
        await socket.server_event({"type": "input_audio_buffer.speech_stopped", "item_id": "no-reply"})
        await socket.server_event({"type": "response.done", "response": {"id": "", "status": status, "output": []}})
        await send_reply(socket, response_id="next", item_id="next-user", text="你好。")
        observed = []
        stream = session.events()
        for _ in range(6):
            observed.append(await asyncio.wait_for(anext(stream), 2))
        assert observed[-1] == ReplyFinished("next")
        assert observed[0] == SpeechStopped("no-reply")
        assert [e for e in observed if isinstance(e, ReplyStarted)] == [ReplyStarted("next", "next-user")]
        assert [e.text for e in observed if isinstance(e, ReplySegment)] == ["你好。"]
    finally:
        await session.close()


@pytest.mark.asyncio
async def test_anonymous_failed_done_retains_provider_error():
    socket = FakeAliyunWebSocket()
    session = await _open_owned_session(socket)
    try:
        await socket.server_event(
            {
                "type": "response.done",
                "event_id": "event-error",
                "response": {"id": "", "status": "failed", "status_details": {"error": {"code": "invalid_value"}}},
            }
        )
        with pytest.raises(RuntimeError, match="receive failed") as caught:
            await asyncio.wait_for(anext(session.events()), 2)
        assert "invalid_value" in str(caught.value.__cause__)
        assert "event-error" in str(caught.value.__cause__)
    finally:
        await session.close()


@pytest.mark.asyncio
@pytest.mark.parametrize(
    ("text", "segments", "playback_seconds"),
    [
        pytest.param("听到了。", 1, 0, id="immediate"),
        pytest.param("听到了。", 1, 3, id="short-playback"),
        pytest.param("听到了。", 1, 20, id="long-playback"),
        pytest.param("第一句。第二句。", 2, 20, id="last-segment-still-playing"),
    ],
)
async def test_call_proactive_waits_full_silence_after_last_playback(
    call_setup,  # noqa: F811
    monkeypatch,
    text,
    segments,
    playback_seconds,
):
    clock = ProactiveClock()
    due = []
    create_timer = Agent.create_proactive_timer

    def timed(self, *, on_due, monotonic, **options):
        def notify(stimulus):
            due.append(clock.now)
            on_due(stimulus)

        return create_timer(self, on_due=notify, monotonic=lambda: clock.now, schedule=clock.schedule, **options)

    monkeypatch.setattr(Agent, "create_proactive_timer", timed)
    stage, socket, transport, _ = await create_stage(call_setup, config={"proactive_idle_seconds": 5})

    def final_packets():
        return [
            item[1:3]
            for item in transport.items
            if isinstance(item, tuple) and item[0] == "pcm" and item[1].startswith("answer-") and item[-1]
        ]

    try:
        await send_reply(socket, response_id="answer", text=text, item_id="user")
        await _eventually(
            lambda: len(final_packets()) == segments and not stage._generating and stage._realize_task.done()
        )
        await stage._on_omni_event(TranscriptFinal("user", "你听到了吗？"))
        *earlier, last = final_packets()
        for stream in earlier:
            stage.playback_completed(*stream)

        def requested_speech():
            return sum(e["type"] == "response.create" for e in socket.sent) > 1  # 排除开场白

        # 服务端已发完，客户端仍在播放最后一段。
        for _ in range(playback_seconds):
            clock.advance(1)
        if due:
            await _eventually(requested_speech)
            pytest.fail(f"最后一段尚未播完，第 {due[0]:g} 秒已触发主动发言")

        stage.playback_completed(*last)
        for _ in range(4):
            clock.advance(1)
        assert not due, "播放结束后未等待完整沉默期"
        clock.advance(1)
        assert due == [playback_seconds + 5]
        await _eventually(requested_speech)
    finally:
        await finish_call(stage)


@pytest.mark.asyncio
async def test_agent_proactive_call_requests_model_once_without_user_response(call_setup):
    stage, socket, _, _ = await create_stage(call_setup, config={"proactive_idle_seconds": 0.03})
    try:
        await _eventually(lambda: len([e for e in socket.sent if e["type"] == "response.create"]) == 2)
        await send_reply(socket, response_id="proactive", text="还想聊聊什么？", item_id=None)
        await asyncio.sleep(0.12)
        assert len([e for e in socket.sent if e["type"] == "response.create"]) == 2
    finally:
        await finish_call(stage)


@pytest.mark.asyncio
async def test_late_final_transcript_still_arms_proactive_after_reply_realized(call_setup):
    stage, socket, transport, _ = await create_stage(call_setup, config={"proactive_idle_seconds": 0.04})
    try:
        await send_reply(socket, response_id="late", text="听到了。", item_id="late-user")
        await _eventually(lambda: not stage._generating and bool(stage._proactive_realized_turns))
        stage.playback_completed(*await _sent_segment(transport, "late"))
        await stage._on_omni_event(TranscriptFinal("late-user", "你好"))
        await _eventually(lambda: len([e for e in socket.sent if e["type"] == "response.create"]) == 2)
    finally:
        await finish_call(stage)


def _lookup_execution(context):
    return d.ExecutionContext(
        origin_request_id="lookup",
        execution_id=str(uuid4()),
        interaction_id=context.identity.interaction_id,
        current_interaction_revision=0,
        cancellation=d.CancellationToken(),
        interaction_context=context,
    )


async def _add_object_member(memory, original_input, original):
    # 新成员模拟后续接入来源的独立接纳，保留既有对象及节点原样。
    value = round_input()
    value = replace(value, source_ref=replace(value.source_ref, record_id="new-source"))
    additional = prepare(value)
    original_object = prepare(original_input).obj
    member = {**additional.nodes[1], "object_id": original.object_ref.node_id}
    await memory._store.write(
        replace(
            additional,
            obj=original_object,
            acceptance={**additional.acceptance, "object_id": original.object_ref.node_id},
            nodes=[member],
            fragments=[additional.fragments[1]],
        )
    )
    return member["id"]


@pytest.mark.asyncio
@pytest.mark.parametrize("remove", [False, True], ids=["revoke", "delete"])
async def test_a30_omni_reverifies_pool_and_requires_fresh_search_for_new_object_member(backend, remove):  # noqa: F811
    configure, engine, _ = backend
    memory = configure()
    value = round_input()
    first = replace(value, materials=value.materials[:2])
    original = await memory.write(ACCESS, first)
    [old_id] = original.memory_ids
    call_id = uuid4()
    from tests.integration.stage.test_call_stage import _ContextDatabase

    context = await make_context_factory(character_id=ACCESS.character_id, database=_ContextDatabase()).create(
        str(call_id), user_id=ACCESS.user_id, mode=ConversationMode.CALL, requested_at=datetime(2026, 11, 1)
    )
    retrieval = MemoryRetrievalSkill(memory=memory)
    lookup = LookupCallMemoryHandler(retrieval)
    action = d.LookupCallMemory(action_id="lookup", response_id="r1", tool_call_id="t1", query="周五答辩")

    def make_agent(socket):
        return Agent(
            character_id=ACCESS.character_id,
            omni_factory=factory(socket),
            narrative=CharacterNarrative("洛天依", "虚拟歌手", "自然"),
            omni_prompt=CallSessionPrompt("res/agent/prompts/realtime_call_prompt.json"),
            call_memory=lookup,
        )

    opened = []

    async def background():
        socket = FakeAliyunWebSocket()
        await make_agent(socket).open_omni_session(
            context, call_id, remaining_setup_time=lambda: 10.0, on_session_created=opened.append
        )
        return socket.sent[0]["session"]["instructions"]

    try:
        first_result = await lookup.realize(action, _lookup_execution(context), None)
        assert [hit.memory_id for hit in first_result.value.hits] == [old_id]
        new_id = await _add_object_member(memory, first, original)
        prompt = await background()
        assert "周五答辩" in prompt and "到时候一起检查" not in prompt
        assert [item.content_ref.node_id for item in context.call_memory.snapshot()] == [old_id]

        fresh = await lookup.realize(action, _lookup_execution(context), None)
        assert {hit.memory_id for hit in fresh.value.hits} == {old_id, new_id}
        with engine.begin() as conn:
            if remove:
                conn.execute(delete(chunks).where(chunks.c.content_id == old_id))
                conn.execute(delete(contents).where(contents.c.id == old_id))
            else:
                conn.execute(update(contents).where(contents.c.id == old_id).values(subject_user_id="different-user"))
        rendered = await background()
        assert "周五答辩" not in rendered and "到时候一起检查" in rendered
        assert [item.content_ref.node_id for item in context.call_memory.snapshot()] == [new_id]
    finally:
        for session in opened:
            await session.close()
        await context.close()
