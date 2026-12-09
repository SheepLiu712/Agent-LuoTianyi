"""到期批次回复：生成、落库与 Say/Sing 计划交付。"""

from dataclasses import replace
from types import SimpleNamespace

import pytest
from support.reply_capabilities import scripted_reply_skills
from support.routing_support import Sink, request

import src.domain.agent as d
from src.agent import Agent
from src.agent.context import SongContent, TextContent, UserContextSnapshot
from src.agent.handlers.stimulus.chat import ChatReplyHandler
from src.agent.handlers.stimulus.router import StimulusRouter
from src.agent.skills.cognitive import (
    ReplyDraft,
)


class _Conversation:
    def __init__(self):
        self.entries = []

    async def append(self, entries):
        self.entries.extend(entries)

    def read(self):
        return SimpleNamespace(summary=SimpleNamespace(text=""), entries=tuple(self.entries))


def context(interaction_id="i", user_id="u", character_id="luotianyi"):
    value = SimpleNamespace(
        identity=SimpleNamespace(interaction_id=interaction_id, user_id=user_id, character_id=character_id)
    )
    value.conversation = _Conversation()
    value.user = SimpleNamespace(read=UserContextSnapshot)
    return value


def deadline_request():
    prepared = d.PreprocessedInput(stimulus_id="m2", text="你好", conversation_entry_ids=("e1",))
    return replace(request(), prepared_inputs=(prepared,))


class Composer:
    def __init__(self, drafts, provisional=None):
        self.drafts = drafts
        self.provisional = provisional
        self.calls = []

    async def generate_drafts(self, skill_invocation, **kwargs):
        kwargs["invocation"] = skill_invocation
        self.calls.append(kwargs)
        return self.drafts


def agent(composer):
    return Agent(
        character_id="luotianyi",
        stimulus_router=StimulusRouter(
            [
                (
                    d.StimulusKind.TEXT_MESSAGE,
                    ChatReplyHandler(scripted_reply_skills(composer)),
                )
            ]
        ),
    )


@pytest.mark.asyncio
async def test_batch_reply_emits_ordered_actions_persists_and_consumes():
    composer = Composer(
        (
            ReplyDraft(content="你好呀", sound_content="你好呀", tone="happy", expression="开心"),
            ReplyDraft(content="唱了《歌》", sound_content="", tone="", expression=None, sing=("歌", "副歌")),
        )
    )
    ctx = context()
    sink = Sink()
    report = await agent(composer).handle_stimulus(deadline_request(), sink, context=ctx)
    thinking, plan, reflection = sink.values
    assert [action.kind for action in thinking.actions] == [d.ActionKind.START_THINKING]
    assert thinking.plan_ordinal == 0
    assert isinstance(plan, d.ActionPlan)
    assert plan.plan_ordinal == 1
    kinds = [action.kind for action in plan.actions]
    assert kinds == [d.ActionKind.SAY, d.ActionKind.SING]
    assert plan.actions[0].content == "你好呀"
    assert plan.actions[0].tone.value == "happy"
    assert plan.actions[0].expression.expression_id == "开心"
    assert plan.actions[1].song_id == "歌" and plan.actions[1].segment_id == "副歌"
    assert plan.actions[1].content == "唱了《歌》"
    assert plan.source_stimulus_ids == ("m2", "m1")
    assert reflection.plan_ordinal == 2
    assert isinstance(reflection.actions[0], d.CognitiveMaintenance)
    assert reflection.actions[0].reason is d.MaintenanceReason.COMPACTION_THRESHOLD
    assert [entry.source for entry in ctx.conversation.entries] == ["agent", "agent"]
    assert isinstance(ctx.conversation.entries[0].content, TextContent)
    assert ctx.conversation.entries[0].content.text == "你好呀"
    assert isinstance(ctx.conversation.entries[1].content, SongContent)
    assert ctx.conversation.entries[1].content.song == "歌"
    assert [action.message_id for action in plan.actions] == [entry.entry_id for entry in ctx.conversation.entries]
    assert report.consumed_pending_stimulus_ids == ("m2", "m1")
    assert report.retained_pending_stimulus_ids == ()
    assert composer.calls[0]["reply_topic"] == "你好"
    assert composer.calls[0]["invocation"].user_id == "u"


@pytest.mark.asyncio
async def test_undeliverable_drafts_do_not_block_valid_reply_or_enter_history():
    composer = Composer(
        (
            ReplyDraft(content="（挥手）", sound_content="", tone="normal", expression="开心"),
            ReplyDraft(content="唱了《未知歌曲》", sound_content="", tone="", expression=None, sing=("未知歌曲", "")),
            ReplyDraft(content="你好呀", sound_content="你好呀", tone="normal", expression="开心"),
        )
    )
    ctx = context()
    sink = Sink()

    report = await agent(composer).handle_stimulus(deadline_request(), sink, context=ctx)

    assert report.request_status is d.HandlingRequestStatus.COMPLETED
    assert [action.kind for action in sink.values[1].actions] == [d.ActionKind.SAY]
    assert [entry.content.text for entry in ctx.conversation.entries] == ["你好呀"]


@pytest.mark.asyncio
async def test_empty_batch_consumes_without_plan_or_persistence():
    composer = Composer(())
    ctx = context()
    sink = Sink()
    report = await agent(composer).handle_stimulus(replace(request(), prepared_inputs=()), sink, context=ctx)
    assert len(sink.values) == 1
    assert isinstance(sink.values[0].actions[0], d.CognitiveMaintenance)
    assert ctx.conversation.entries == []
    assert report.consumed_pending_stimulus_ids == ("m2", "m1")
    assert composer.calls == []
