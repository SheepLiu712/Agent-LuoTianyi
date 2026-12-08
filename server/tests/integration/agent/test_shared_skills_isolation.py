"""所有 Agent 共用 Skill 实例，同时按调用身份隔离角色和用户。"""

import asyncio
from datetime import datetime, timezone
from types import SimpleNamespace
from unittest.mock import AsyncMock, call

import pytest
import src.domain.agent as d
from src.agent.handlers.reply_skills import ReplySkills
from src.agent.handlers.stimulus.chat import ChatReplyHandler
from src.agent.memory.contracts import MemoryAccess, MemoryCandidates, MemoryQuery
from src.agent.skills.cognitive import ReplyDraft
from src.agent.skills.contracts import SkillInvocation, TopicExtraction
from src.agent.skills.memory_retrieval import MemoryRetrievalSkill
from src.agent_runtime.agent_runtime import AgentRuntime
from src.infrastructure.persistence.database.sql_database import User
from support.reply_skill import make_reply_skill
from support.retrieval import stub_singing
from tests.integration.agent.test_memory_v1_chat_pipeline import CHARACTER, USER
from tests.integration.agent.test_memory_v1_chat_pipeline import setup as chat_pipeline  # noqa: F401
from tests.integration.persistence.test_memory_v1_search import fact


class Generator:
    def __init__(self, label: str, gate: asyncio.Event) -> None:
        self.label = label
        self.gate = gate
        self.calls: list[dict] = []

    async def generate(self, **kwargs):
        self.calls.append(kwargs)
        await self.gate.wait()
        return (
            ReplyDraft(
                content=f"{self.label}:{kwargs['reply_topic']}",
                sound_content="",
                tone="normal",
                expression=None,
            ),
        )


@pytest.mark.asyncio
async def test_interleaved_chat_handlers_only_inject_each_users_private_memory(chat_pipeline):  # noqa: F811
    configure, _ = chat_pipeline
    env, _ = configure()
    second_user = "user-2"
    with env.database.open_sql_session() as db:
        db.add(User(uuid=second_user, username=second_user, password="test"))
        db.commit()
    first_private = "答辩地点是甲楼 701"
    second_private = "答辩地点是乙楼 902"
    for user, text in ((USER, first_private), (second_user, second_private)):
        await env.memory.write(MemoryAccess(CHARACTER, user), fact(user, text, user=user, character=CHARACTER))
    contexts = {user: env.context(user) for user in (USER, second_user)}
    req_a, req_b = await asyncio.gather(
        env.batch(contexts[USER], "请核对答辩地点，用户甲"),
        env.batch(contexts[second_user], "请核对答辩地点，用户乙"),
    )
    await asyncio.gather(env.deliver(req_b, contexts[second_user]), env.deliver(req_a, contexts[USER]))
    prompts = {prompt["reply_topic"]: prompt["extra_knowledge"] for prompt in env.model.prompts}
    a, b = prompts["请核对答辩地点，用户甲"], prompts["请核对答辩地点，用户乙"]
    assert first_private in a and second_private not in a
    assert second_private in b and first_private not in b


class Singing:
    def __init__(self) -> None:
        self.calls: list[str] = []

    async def build_sing_plan(self, character_id, attempts, **kwargs):
        self.calls.append(character_id)
        return None

    def get_segment_lyrics(self, character_id, song, segment):
        return ""


def invocation(character_id: str, user_id: str) -> SkillInvocation:
    return SkillInvocation(
        character_id=character_id,
        user_id=user_id,
        interaction_id=f"interaction-{user_id}",
        cancellation=d.CancellationToken(),
    )


@pytest.mark.asyncio
async def test_shared_composition_keeps_two_agents_and_users_isolated():
    gate = asyncio.Event()
    search = AsyncMock(return_value=MemoryCandidates(()))
    retrieval = MemoryRetrievalSkill(
        {}, memory=SimpleNamespace(search=search), memories={}, singing=None, knowledge=None
    )
    generators = {
        "agent-a": Generator("a", gate),
        "agent-b": Generator("b", gate),
    }
    singing = Singing()
    skill = ReplySkills(
        topic_extraction=SimpleNamespace(
            extract=AsyncMock(
                side_effect=[
                    TopicExtraction(memory_queries=("query-a",), sing_attempts=("song-a",)),
                    TopicExtraction(memory_queries=("query-b",), sing_attempts=("song-b",)),
                ]
            )
        ),
        retrieval=retrieval,
        singing=stub_singing(singing),
        reply=make_reply_skill(generators),
    )

    now = datetime.now(timezone.utc)
    query_a = MemoryQuery("query-a", now, "UTC", ("user",))
    query_b = MemoryQuery("query-b", now, "UTC", ("user",))

    async def run(actor, query):
        # SPEC A23 在回复前分别按身份召回，旧主题模型只用于演唱。
        await retrieval.search_memory(actor, query=query, association="context", max_candidates=5)
        return await ChatReplyHandler(skill)._generate_reply(
            actor, user_context=SimpleNamespace(), reply_topic=f"topic-{actor.user_id[-1]}", conversation_history=""
        )

    tasks = (
        asyncio.create_task(run(invocation("agent-a", "user-a"), query_a)),
        asyncio.create_task(run(invocation("agent-b", "user-b"), query_b)),
    )
    await asyncio.sleep(0)
    gate.set()
    replies_a, replies_b = await asyncio.gather(*tasks)
    search.assert_has_awaits(
        [
            call(MemoryAccess("agent-a", "user-a"), query_a, max_candidates=5, association="context"),
            call(MemoryAccess("agent-b", "user-b"), query_b, max_candidates=5, association="context"),
        ],
        any_order=True,
    )
    assert sorted(singing.calls) == ["agent-a", "agent-b"]
    assert replies_a.drafts[0].content == "a:topic-a"
    assert replies_b.drafts[0].content == "b:topic-b"


def test_runtime_agents_reference_the_same_skill_instances(runtime_dependencies):
    kwargs, _ = runtime_dependencies
    runtime = AgentRuntime(**kwargs)
    try:
        first = runtime.get_agent("luotianyi")
        second = runtime.get_agent("miku")
        first_say = first._action_router.resolve(d.ActionKind.SAY)
        second_say = second._action_router.resolve(d.ActionKind.SAY)
        first_reply = first._stimulus_router.resolve(d.StimulusKind.INTERACTION_DEADLINE)
        second_reply = second._stimulus_router.resolve(d.StimulusKind.INTERACTION_DEADLINE)

        assert first_say._speaking is runtime.skills.speaking
        assert second_say._speaking is runtime.skills.speaking
        assert first_reply._skills.reply is runtime.skills.reply
        assert first_reply._skills.retrieval is runtime.skills.memory_retrieval
        assert second_reply._skills.reply is runtime.skills.reply
        assert second_reply._skills.topic_extraction is runtime.skills.topic_extraction
    finally:
        asyncio.run(runtime.shutdown())


@pytest.mark.asyncio
async def test_audio_registration_failure_does_not_silently_disable_skill(runtime_dependencies):
    kwargs, _ = runtime_dependencies

    def reject_registration(*_args):
        raise ValueError("audio model configuration missing")

    kwargs["llm_service"].register_audio_model_module = reject_registration
    with pytest.raises(ValueError, match="audio model configuration missing"):
        AgentRuntime(**kwargs)


@pytest.mark.asyncio
async def test_missing_audio_registration_capability_is_not_silently_ignored(runtime_dependencies):
    kwargs, _ = runtime_dependencies
    del kwargs["llm_service"].register_audio_model_module
    with pytest.raises(AttributeError, match="register_audio_model_module"):
        AgentRuntime(**kwargs)
