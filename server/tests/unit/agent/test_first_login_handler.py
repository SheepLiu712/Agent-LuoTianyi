"""首次登录主动欢迎 handler 的失败结算。"""

from dataclasses import replace
from datetime import datetime, timezone
from types import SimpleNamespace
from unittest.mock import AsyncMock
from zoneinfo import ZoneInfo

import pytest
from support.reply_capabilities import scripted_reply_skills
from support.skill_support import invocation

import src.domain.agent as d
from src.agent import Agent
from src.agent.handlers.stimulus import proactive as proactive_module
from src.agent.handlers.stimulus.proactive import FirstLoginHandler
from src.agent.handlers.stimulus.proactive_speech import ProactiveSpeechHandler
from src.agent.handlers.stimulus.router import StimulusRouter
from src.agent.skills.cognitive import ReplyDraft
from src.agent.skills.expression.prepared_speech import PreparedSpeechCatalog
from src.agent_runtime import agent_runtime as runtime_module


class PlanSink:
    def __init__(self) -> None:
        self.values: list[d.ActionPlan] = []

    async def emit(self, plan: d.ActionPlan) -> d.PlanReceipt:
        self.values.append(plan)
        return d.PlanReceipt(
            plan_id=plan.plan_id,
            status=d.PlanAcceptanceStatus.ACCEPTED,
        )


class Composer:
    def __init__(self, drafts=()):
        self.drafts = tuple(drafts)
        self.calls = []

    async def generate_drafts(self, invocation, **kwargs):
        self.calls.append({"invocation": invocation, **kwargs})
        return self.drafts


class CancellingComposer(Composer):
    async def generate_drafts(self, invocation, **kwargs):
        result = await super().generate_drafts(invocation, **kwargs)
        invocation.cancellation.cancel(d.CancellationReason.SUPERSEDED)
        return result


class Conversation:
    def __init__(self):
        self.entries = []

    async def append(self, values) -> None:
        self.entries.extend(values)

    def read(self):
        return SimpleNamespace(summary=SimpleNamespace(text="已有总结"), entries=tuple(self.entries))


def first_login_request(reason: str = "first_login") -> d.HandleStimulusRequest:
    stimulus = d.ProactivePromptDue(
        stimulus_id="first-login",
        schema_version=1,
        occurred_at=datetime.now(timezone.utc),
        source=d.StimulusSource.STAGE,
        target_character_ids=("luotianyi",),
        user_id="user",
        ephemeral=True,
        reason=d.ProactiveReason(value=reason),
        due_at=datetime.now(timezone.utc),
        dedup_key="first-login:user:luotianyi",
        fact_refs=(),
        events=(
            ()
            if reason == "first_login"
            else (
                d.EventReminder(
                    event_id="event",
                    event_type=reason,
                    title="中秋节",
                    description="赏月团圆",
                    trigger_key="day_of_event",
                ),
            )
        ),
    )
    return d.HandleStimulusRequest(
        request_id="request",
        stimulus=stimulus,
        interaction=d.ChatInteractionSnapshot(
            interaction_id="interaction",
            interaction_revision=1,
            user_id="user",
            pending_stimuli=(),
            now=datetime.now(timezone.utc),
            timezone=ZoneInfo("Asia/Shanghai"),
            supported_outputs=frozenset(
                {
                    d.AgentOutputKind.TEXT_FINAL,
                    d.AgentOutputKind.AUDIO_CHUNK,
                    d.AgentOutputKind.EXPRESSION,
                    d.AgentOutputKind.MESSAGE_END,
                }
            ),
            response_deadline=None,
            connection_state=d.ConnectionState.CONNECTED,
        ),
        cancellation=d.CancellationToken(),
        prepared_inputs=(),
        purpose=d.HandlePurpose.PROCESS,
    )


@pytest.mark.asyncio
async def test_missing_prepared_name_fails_without_silent_skip(monkeypatch):
    # Given: the configured first welcome name does not exist in the manifest.
    logged = []
    logger = SimpleNamespace(error=lambda message, *values: logged.append(message % values))
    monkeypatch.setattr(proactive_module, "get_logger", lambda _: logger)
    handler = FirstLoginHandler(
        prepared_names=("missing",),
        prepared_speech=PreparedSpeechCatalog({}),
    )
    agent = Agent(
        character_id="luotianyi",
        stimulus_router=StimulusRouter(((d.StimulusKind.PROACTIVE_PROMPT_DUE, handler),)),
    )
    sink = PlanSink()
    conversation = SimpleNamespace(append=pytest.fail)
    context = SimpleNamespace(
        identity=SimpleNamespace(
            interaction_id="interaction",
            character_id="luotianyi",
            user_id="user",
        ),
        conversation=conversation,
    )

    # When: the real facade dispatches the first-login stimulus.
    report = await agent.handle_stimulus(first_login_request(), sink, context=context)

    # Then: the entry fails with a stable report and an actionable log.
    assert report.request_status is d.HandlingRequestStatus.FAILED
    assert report.error_code is d.HandlingErrorCode.DEPENDENCY_UNAVAILABLE
    assert report.emitted_plan_ids == ()
    assert sink.values == []
    assert any("missing" in message for message in logged)


@pytest.mark.asyncio
async def test_runtime_injects_configured_names_into_real_handler(runtime_dependencies):
    # Given: AgentRuntime receives the owner-approved first-login config contract.
    kwargs = runtime_dependencies
    kwargs["config"]["proactive"] = {
        "first_login": {"prepared_names": ["welcome_1", "welcome_2"]},
    }

    # When: the production runtime assembles the stimulus router.
    runtime = runtime_module.AgentRuntime(**kwargs)
    try:
        handler = runtime.get_agent()._stimulus_router.resolve(d.StimulusKind.PROACTIVE_PROMPT_DUE)

        # Then: the placeholder is replaced and configured order is retained.
        assert isinstance(handler, FirstLoginHandler)
        assert handler._prepared_names == ("welcome_1", "welcome_2")
        proactive = runtime.get_agent()._stimulus_router.resolve(d.StimulusKind.PROACTIVE_SPEECH_DUE)
        assert proactive._skills.reply is runtime.skills.reply
    finally:
        await runtime.shutdown()


@pytest.mark.asyncio
async def test_due_reminder_generates_then_persists_and_emits_formal_reply():
    # Given: a non-first-login due fact reaches the real proactive handler.
    composer = Composer(
        (
            ReplyDraft(
                content="今天好像有个特别的日子，你有什么安排吗？",
                sound_content="今天好像有个特别的日子，你有什么安排吗？",
                tone="happy",
                expression="smile",
            ),
        )
    )
    handler = ProactiveSpeechHandler(
        events=SimpleNamespace(
            list_due=lambda **kwargs: (
                SimpleNamespace(
                    event_id="event",
                    reason="holiday",
                    title="中秋节",
                    description="赏月团圆",
                    trigger_key="day_of_event",
                    character_id="luotianyi",
                    is_notified=False,
                    is_personal=False,
                    target_user_id=None,
                ),
            )
        ),
        skills=scripted_reply_skills(composer),
    )
    agent = Agent(
        character_id="luotianyi",
        stimulus_router=StimulusRouter(((d.StimulusKind.PROACTIVE_SPEECH_DUE, handler),)),
    )
    sink = PlanSink()
    conversation = Conversation()
    context = SimpleNamespace(
        identity=SimpleNamespace(
            interaction_id="interaction",
            character_id="luotianyi",
            user_id="user",
        ),
        conversation=conversation,
        user=SimpleNamespace(read=lambda: SimpleNamespace(), current=AsyncMock(side_effect=lambda: SimpleNamespace())),
    )

    # When: Agent handles the reminder through its public handle entrypoint.
    report = await agent.handle_stimulus(
        proactive_request(),
        sink,
        context=context,
    )

    # Then: the prompt stays internal; only the generated reply is persisted and realized.
    assert report.request_status is d.HandlingRequestStatus.COMPLETED
    assert composer.calls[0]["reply_topic"] == "今天是中秋节，请结合这一天的具体意义送上祝福，并关心用户的安排。"
    assert composer.calls[0]["conversation_history"] == "已有总结"
    assert [entry.content.text for entry in conversation.entries] == ["今天好像有个特别的日子，你有什么安排吗？"]
    assert len(sink.values) == 1
    assert len(sink.values[0].actions) == 2
    assert isinstance(sink.values[0].actions[-1], d.MarkTopicShared)
    action = sink.values[0].actions[0]
    assert isinstance(action, d.Say)
    assert action.content == "今天好像有个特别的日子，你有什么安排吗？"
    assert action.sound_content == action.content
    assert action.tone.value == "happy"
    assert action.expression.expression_id == "smile"
    assert action.message_id == conversation.entries[0].entry_id


@pytest.mark.asyncio
async def test_due_reminder_with_no_deliverable_generation_does_not_persist_prompt_or_emit_plan():
    composer = Composer((ReplyDraft(content="", sound_content="", tone="normal", expression=None),))
    handler = ProactiveSpeechHandler(
        events=SimpleNamespace(
            list_due=lambda **kwargs: (
                SimpleNamespace(
                    event_id="event",
                    reason="holiday",
                    title="中秋节",
                    description="赏月团圆",
                    trigger_key="day_of_event",
                    character_id="luotianyi",
                    is_notified=False,
                    is_personal=False,
                    target_user_id=None,
                ),
            )
        ),
        skills=scripted_reply_skills(composer),
    )
    agent = Agent(
        character_id="luotianyi",
        stimulus_router=StimulusRouter(((d.StimulusKind.PROACTIVE_SPEECH_DUE, handler),)),
    )
    sink = PlanSink()
    conversation = Conversation()
    context = SimpleNamespace(
        identity=SimpleNamespace(interaction_id="interaction", character_id="luotianyi", user_id="user"),
        conversation=conversation,
        user=SimpleNamespace(read=lambda: SimpleNamespace(), current=AsyncMock(side_effect=lambda: SimpleNamespace())),
    )

    report = await agent.handle_stimulus(proactive_request(), sink, context=context)

    assert report.request_status is d.HandlingRequestStatus.FAILED
    assert report.emitted_plan_ids == ()
    assert conversation.entries == []
    assert sink.values == []


@pytest.mark.asyncio
async def test_cancelled_due_reminder_does_not_persist_or_emit_late_generation():
    composer = CancellingComposer(
        (ReplyDraft(content="过期回复", sound_content="过期回复", tone="normal", expression=None),)
    )
    request = proactive_request()
    handler = ProactiveSpeechHandler(
        events=SimpleNamespace(
            list_due=lambda **kwargs: (
                SimpleNamespace(
                    event_id="event",
                    reason="holiday",
                    title="中秋节",
                    description="赏月团圆",
                    trigger_key="day_of_event",
                    character_id="luotianyi",
                    is_notified=False,
                    is_personal=False,
                    target_user_id=None,
                ),
            )
        ),
        skills=scripted_reply_skills(composer, call=invocation(cancellation=request.cancellation)),
    )
    agent = Agent(
        character_id="luotianyi",
        stimulus_router=StimulusRouter(((d.StimulusKind.PROACTIVE_SPEECH_DUE, handler),)),
    )
    sink = PlanSink()
    conversation = Conversation()
    context = SimpleNamespace(
        identity=SimpleNamespace(interaction_id="interaction", character_id="luotianyi", user_id="user"),
        conversation=conversation,
        user=SimpleNamespace(read=lambda: SimpleNamespace(), current=AsyncMock(side_effect=lambda: SimpleNamespace())),
    )

    report = await agent.handle_stimulus(request, sink, context=context)

    assert report.request_status is d.HandlingRequestStatus.CANCELLED
    assert conversation.entries == []
    assert sink.values == []


def proactive_request():
    req = first_login_request()
    return replace(
        req,
        stimulus=d.ProactiveSpeechDue(
            stimulus_id="proactive",
            schema_version=1,
            occurred_at=req.interaction.now,
            source=d.StimulusSource.AGENT,
            target_character_ids=("luotianyi",),
            user_id="user",
            ephemeral=True,
            generation=1,
        ),
    )
