"""共享对话压缩技能。"""

import asyncio

import pytest
from support import context_support
from support.context_support import entry, factory

from src.agent.context import ConversationMode
from src.agent.skills.cognitive_maintenance._compaction import _ConversationCompaction
from src.domain.model_call import ModelCall

# Pytest registers this imported fixture; an assignment avoids shadowing an import in test arguments.
database = context_support.database


class LLM:
    def __init__(self):
        self.registrations = []
        self.calls = []

    def register_llm_module(self, name, config):
        self.registrations.append((name, config))
        return self

    async def generate_response(self, **kwargs):
        self.calls.append(kwargs)
        return " 新总结 "


def skill(llm, keep=1):
    return _ConversationCompaction(
        {"raw_conversation_context_limit": 2, "not_zip_conversation_count": keep, "llm_module": {"model": "test"}}, llm
    )


@pytest.mark.asyncio
@pytest.mark.parametrize("keep", [0, 1])
async def test_skill_generates_result_without_mutating_context(database, keep):
    llm = LLM()
    compactor = skill(llm, keep)
    context = await factory(database).create("i", mode=ConversationMode.CHAT, user_id="u")
    await context.conversation.append((entry(1), entry(2)))
    assert await compactor.compact(context.conversation, call=ModelCall.task()) is None
    assert llm.calls == []
    await context.conversation.append((entry(3),))
    before = context.conversation.read()
    result = await compactor.compact(context.conversation, call=ModelCall.task())
    assert result.covered_entry_ids == (("1", "2") if keep else ("1", "2", "3"))
    assert result.summary.text == "新总结"
    assert ("消息3" in llm.calls[0]["recent_conversation"]) is (keep == 0)
    assert context.conversation.read() == before
    assert len(llm.registrations) == 1


@pytest.mark.asyncio
@pytest.mark.parametrize("failure", ["empty", "exception"])
async def test_model_failure_does_not_write(database, failure):
    class Failed(LLM):
        async def generate_response(self, **kwargs):
            if failure == "exception":
                raise RuntimeError("model failed")
            return " "

    context = await factory(database).create("i", mode=ConversationMode.CHAT, user_id="u")
    await context.conversation.append((entry(1), entry(2), entry(3)))
    before = context.conversation.read()
    with pytest.raises((ValueError, RuntimeError)):
        await skill(Failed()).compact(context.conversation, call=ModelCall.task())
    assert context.conversation.read() == before


@pytest.mark.asyncio
async def test_shared_skill_keeps_concurrent_contexts_separate(database):
    class Echo(LLM):
        async def generate_response(self, **kwargs):
            await asyncio.sleep(0)
            return kwargs["recent_conversation"]

    compactor = skill(Echo())
    a = await factory(database).create("a", mode=ConversationMode.CHAT, user_id="u")
    from support.context_support import make_context_factory

    b = await make_context_factory(character_id="miku", database=database).create(
        "b", mode=ConversationMode.CHAT, user_id="u"
    )
    await a.conversation.append((entry(1), entry(2), entry(3)))
    await b.conversation.append((entry(4), entry(5), entry(6)))
    ra, rb = await asyncio.gather(
        compactor.compact(a.conversation, call=ModelCall.task()),
        compactor.compact(b.conversation, call=ModelCall.task()),
    )
    assert ra.covered_entry_ids == ("1", "2")
    assert rb.covered_entry_ids == ("4", "5")
    assert "消息4" not in ra.summary.text
    assert "消息1" not in rb.summary.text


@pytest.mark.asyncio
async def test_runtime_registers_compaction_once_for_all_characters(runtime_dependencies):
    from src.agent_runtime.agent_runtime import AgentRuntime

    kwargs = runtime_dependencies
    original = kwargs["llm_service"].register_llm_module
    calls = []

    def register(name, config, **kwargs):
        calls.append(name)
        return original(name, config, **kwargs)

    kwargs["llm_service"].register_llm_module = register
    kwargs["config"].setdefault("skills", {})["cognitive_maintenance"]["conversation_compaction"] = {
        "llm_module": {"model": "test"}
    }
    runtime = AgentRuntime(**kwargs)
    try:
        assert runtime.character_ids == ("luotianyi", "miku")
        assert calls.count("conversation_context_summary") == 1
        assert not hasattr(runtime.skills, "conversation_compaction")
        assert not hasattr(runtime.skills, "call_maintenance")
    finally:
        await runtime.shutdown()


@pytest.mark.asyncio
async def test_append_while_skill_generates_summary_survives_application(database):
    started, proceed = asyncio.Event(), asyncio.Event()

    class Paused(LLM):
        async def generate_response(self, **kwargs):
            started.set()
            await proceed.wait()
            return "总结"

    context = await factory(database).create("i", mode=ConversationMode.CHAT, user_id="u")
    await context.conversation.append((entry(1), entry(2), entry(3)))
    task = asyncio.create_task(skill(Paused()).compact(context.conversation, call=ModelCall.task()))
    await asyncio.wait_for(started.wait(), 5)
    await context.conversation.append((entry(4),))
    proceed.set()
    result = await task
    await context.conversation.compact(result)
    assert [e.entry_id for e in context.conversation.read().entries] == ["3", "4"]


@pytest.mark.parametrize(
    "field", ["raw_conversation_context_limit", "not_zip_conversation_count", "forget_conversation_days"]
)
@pytest.mark.parametrize("value", [True, "60", 1.5, None, -1])
def test_compaction_validates_own_config_before_registering(field, value):
    llm = LLM()
    with pytest.raises((TypeError, ValueError), match=field):
        _ConversationCompaction({field: value, "llm_module": {"model": "test"}}, llm)
    assert llm.registrations == []


@pytest.mark.parametrize("config", [[], None, "config"])
def test_compaction_rejects_non_dictionary_config(config):
    with pytest.raises(TypeError, match="conversation_compaction"):
        _ConversationCompaction(config, LLM())


@pytest.mark.parametrize("module_config", [{}, {"custom_nested": {"provider": "value"}}, "invalid-child-config"])
def test_compaction_passes_child_config_unchanged_to_owner(module_config):
    llm = LLM()
    _ConversationCompaction({"llm_module": module_config, "future_submodule": {}}, llm)
    assert llm.registrations[0][1] is module_config


def test_compaction_rejects_keep_count_exceeding_threshold():
    llm = LLM()
    with pytest.raises(ValueError, match="not_zip_conversation_count"):
        _ConversationCompaction({"raw_conversation_context_limit": 1}, llm)
    assert llm.registrations == []


def test_compaction_propagates_child_configuration_error():
    class Rejecting(LLM):
        def register_llm_module(self, name, config):
            raise ValueError("llm_module.prompt_name is required")

    with pytest.raises(ValueError, match="llm_module.prompt_name"):
        _ConversationCompaction({"llm_module": {}}, Rejecting())
