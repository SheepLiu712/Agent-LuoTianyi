from datetime import datetime, timezone
from types import SimpleNamespace
from uuid import uuid4

import pytest
from support.maintenance import ProfileMemory
from support.model_service import make_call_summary

import src.domain.agent as d
from src.agent.context import (
    ContextIdentity,
    ConversationContext,
    ConversationEntry,
    ConversationSnapshot,
    ConversationSummary,
    TextContent,
)
from src.agent.context._conversation_store import EphemeralCallConversationStore
from src.agent.skills.cognitive.call_settlement import (
    CallSummaryMaterial,
    CallSummaryStatus,
    render_call_turns,
)
from src.agent.skills.cognitive_maintenance._call import _CallMaintenance, _maintenance_digest
from src.agent.skills.contracts import SkillInvocation
from src.domain.call import (
    CallEndReason,
    CallFinalSnapshot,
    CallFinalTurn,
    CallOutcome,
    CallReplyStatus,
    CallTerminalFacts,
)
from src.domain.model_call import ModelCall


def _snapshot(*, turns=(), progress=0):
    call_id = uuid4()
    return CallFinalSnapshot(
        CallTerminalFacts(call_id, CallOutcome.CONNECTED, CallEndReason.USER_HANGUP, 1000, datetime.now(timezone.utc)),
        turns,
        progress,
    )


def _invocation():
    return SkillInvocation("luotianyi", ModelCall.task("user"), "call", d.CancellationToken())


@pytest.mark.asyncio
async def test_call_summary_empty_retry_fallback_and_length_limit():
    empty = await make_call_summary({"luotianyi": SimpleNamespace()}).generate(
        _invocation(), material=CallSummaryMaterial(ConversationSnapshot(), (), 0)
    )
    assert empty.status is CallSummaryStatus.EMPTY

    class Model:
        def __init__(self):
            self.calls = 0

        async def generate_response(self, *, call, **kwargs):
            self.calls += 1
            return "x" * 201 if self.calls == 1 else ""

    model = Model()
    snapshot = _snapshot(turns=(CallFinalTurn(1, "用户事实", CallReplyStatus.COMPLETED, "正式回复"),))
    material = CallSummaryMaterial(ConversationSnapshot(), snapshot.completed_turns, 0)
    result = await make_call_summary({"luotianyi": model}).generate(_invocation(), material=material)
    assert result.status is CallSummaryStatus.FAILED
    assert model.calls == 1
    result = await make_call_summary({}).generate(_invocation(), material=material)
    assert result.status is CallSummaryStatus.FAILED


@pytest.mark.asyncio
async def test_call_summary_combines_working_prefix_and_tail_without_mutating_context_or_seed():
    def entry(entry_id, text):
        return ConversationEntry(entry_id, datetime(2026, 1, 1), "user", TextContent(text))

    seed = ConversationSnapshot(ConversationSummary("old seed summary"), (entry("e1", "old seed fact"),))
    conversation = ConversationContext(
        identity=ContextIdentity("luotianyi", "call", "user"),
        _store=EphemeralCallConversationStore(seed),
    )
    await conversation.append((entry("call-turn-2-user", "uncompressed call tail"),))
    conversation._store.update_working_summary(ConversationSummary("maintained call prefix"))

    class Model:
        def __init__(self):
            self.inputs = []

        async def generate_response(self, *, call, **kwargs):
            self.call = call
            self.inputs.append(kwargs)
            return "updated complete call summary"

    model = Model()
    result = await make_call_summary({"luotianyi": model}).generate(
        _invocation(),
        material=CallSummaryMaterial(
            conversation.read_working(),
            (
                CallFinalTurn(1, "already compressed fact", CallReplyStatus.COMPLETED, "compressed reply"),
                CallFinalTurn(2, "uncompressed call tail", CallReplyStatus.NOT_STARTED, None),
                CallFinalTurn(3, "missing accepted fact", CallReplyStatus.INTERRUPTED, "unplayed draft"),
            ),
            1,
        ),
    )

    assert result.status is CallSummaryStatus.GENERATED
    assert result.summary == "updated complete call summary"
    assert model.call.user_id == "user" and not model.call.allow_client
    assert model.inputs == [
        {
            "completed_turns": (
                "本次通话已有摘要：maintained call prefix",
                "user：uncompressed call tail",
                "用户：missing accepted fact",
            )
        }
    ]
    assert "old seed" not in repr(model.inputs)
    working = conversation.read_working()
    assert working.summary.text == "maintained call prefix"
    assert conversation.read().summary.text == "old seed summary"
    assert tuple(item.entry_id for item in working.entries) == ("call-turn-2-user",)


def test_call_settlement_input_keeps_all_user_facts_and_only_completed_formal_reply():
    snapshot = _snapshot(
        turns=(
            CallFinalTurn(1, "已完整回复的用户事实", CallReplyStatus.COMPLETED, "完整角色回复"),
            CallFinalTurn(2, "尚未回复的用户事实", CallReplyStatus.NOT_STARTED, None),
            CallFinalTurn(3, "失败轮次用户事实", CallReplyStatus.FAILED, None),
            CallFinalTurn(4, "打断轮次用户事实", CallReplyStatus.INTERRUPTED, "未完整播放的partial文本"),
        )
    )

    assert render_call_turns(snapshot) == (
        "用户：已完整回复的用户事实\n角色：完整角色回复",
        "用户：尚未回复的用户事实",
        "用户：失败轮次用户事实",
        "用户：打断轮次用户事实",
    )


def test_settlement_digest_changes_with_user_or_reply_fact_and_is_stable_for_same_snapshot():
    first = _snapshot(turns=(CallFinalTurn(1, "用户事实", CallReplyStatus.NOT_STARTED, None),))
    changed_user = CallFinalSnapshot(
        first.terminal,
        (CallFinalTurn(1, "不同用户事实", CallReplyStatus.NOT_STARTED, None),),
        0,
    )
    changed_reply = CallFinalSnapshot(
        first.terminal,
        (CallFinalTurn(1, "用户事实", CallReplyStatus.COMPLETED, "正式回复"),),
        0,
    )

    assert _maintenance_digest(first) == _maintenance_digest(first)
    assert _maintenance_digest(first) != _maintenance_digest(changed_user)
    assert _maintenance_digest(first) != _maintenance_digest(changed_reply)


@pytest.mark.asyncio
async def test_call_maintenance_without_repository_does_not_reuse_proposals_across_calls():
    memory = ProfileMemory(proposal="喜欢音乐的用户")
    skill = _CallMaintenance(memory)
    snapshot = _snapshot(turns=(CallFinalTurn(1, "用户事实", CallReplyStatus.COMPLETED, "正式回复"),))
    assert await skill.maintain(
        _invocation(), snapshot, current_profile="", settlement_input_digest=_maintenance_digest(snapshot)
    ) == (1, "喜欢音乐的用户")
    memory.proposal = "喜欢唱歌的用户"
    second = _snapshot(turns=(CallFinalTurn(1, "用户喜欢唱歌", CallReplyStatus.COMPLETED, "正式回复"),))
    assert await skill.maintain(
        _invocation(), second, current_profile="", settlement_input_digest=_maintenance_digest(second)
    ) == (1, "喜欢唱歌的用户")
    assert len(memory.profile_inputs) == 2
    assert memory.commits == []


@pytest.mark.asyncio
async def test_summary_deduplicates_merged_confirmed_replies_and_formal_entries():
    class Model:
        async def generate_response(self, *, call, **kwargs):
            self.lines = kwargs["completed_turns"]
            return "概要"

    model = Model()
    entries = (
        ConversationEntry("call-turn-1-user", datetime(2026, 1, 1), "user", TextContent("问题一")),
        ConversationEntry("call-turn-2-agent-response", datetime(2026, 1, 1), "agent", TextContent("已确认合并回复")),
    )
    turns = (
        CallFinalTurn(1, "问题一", CallReplyStatus.COMPLETED, "草稿", 2, "已确认合并回复"),
        CallFinalTurn(2, "问题二", CallReplyStatus.COMPLETED, "草稿", 2, "已确认合并回复"),
        CallFinalTurn(3, "问题三", CallReplyStatus.INTERRUPTED, "未播放回复"),
    )
    await make_call_summary({"luotianyi": model}).generate(
        _invocation(), material=CallSummaryMaterial(ConversationSnapshot(entries=entries), turns, 0)
    )
    combined = "\n".join(model.lines)
    assert combined.count("问题一") == 1
    assert combined.count("问题二") == 1
    assert combined.count("已确认合并回复") == 1
    assert "草稿" not in combined
    assert "未播放回复" not in combined
