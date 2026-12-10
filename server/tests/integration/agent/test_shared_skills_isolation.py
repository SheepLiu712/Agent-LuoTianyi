"""所有 Agent 共用 Skill 实例，同时按调用身份隔离角色和用户。"""

import asyncio

import pytest

import src.domain.agent as d
from src.agent.memory.contracts import MemoryAccess
from src.agent_runtime.agent_runtime import AgentRuntime
from src.infrastructure.persistence.database.sql_database import User
from tests.integration.agent.test_memory_v1_chat_pipeline import CHARACTER, USER
from tests.integration.agent.test_memory_v1_chat_pipeline import setup as chat_pipeline  # noqa: F401
from tests.integration.persistence.test_memory_v1_search import fact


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
        assert second_reply._skills.reply is runtime.skills.reply
        assert second_reply._skills.singing_decision is runtime.skills.singing_decision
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
