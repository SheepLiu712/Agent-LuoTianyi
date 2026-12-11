"""通过真实运行时构造和查找验证 Agent 门面身份。"""

import asyncio
import threading

import pytest

import src.domain.agent as d
from src.agent_runtime import agent_runtime as runtime_module


def test_lookup_returns_cached_facade(runtime):
    default = runtime.get_agent()
    assert default is runtime.get_agent("luotianyi")
    assert default is not runtime.get_agent("miku")
    assert callable(getattr(default, "handle_stimulus", None)), "get_agent 尚未返回两接口门面"
    assert callable(getattr(default, "realize_action_plan", None))


def test_runtime_reuses_stateless_handlers_within_each_agent(runtime):
    agent = runtime.get_agent()
    stimulus_handlers = agent._stimulus_router._handlers
    preprocessing_kinds = (
        d.StimulusKind.TEXT_MESSAGE,
        d.StimulusKind.IMAGE_MESSAGE,
        d.StimulusKind.VOICE_MESSAGE,
        d.StimulusKind.USER_TYPING,
        d.StimulusKind.IMAGE_SELECTION_OPENED,
        d.StimulusKind.IMAGE_SELECTION_CLOSED,
    )
    preprocessing = stimulus_handlers[preprocessing_kinds[0]]
    assert all(stimulus_handlers[kind] is preprocessing for kind in preprocessing_kinds)

    song_learned = stimulus_handlers[d.StimulusKind.SONG_LEARNED]
    request_learning = agent._action_router._handlers[d.ActionKind.REQUEST_SONG_LEARNING]
    assert song_learned._experience is runtime.skills.memory_write
    assert song_learned._singing is runtime.skills.singing
    assert request_learning._dispatch is runtime.skills.song_learning_tasks


@pytest.mark.parametrize("character_id", ["missing", "disabled", "", " "])
def test_explicit_invalid_character_never_falls_back(runtime, character_id):
    with pytest.raises(KeyError):
        runtime.get_agent(character_id)


@pytest.mark.parametrize("character_id", [0, False, [], {}])
def test_lookup_rejects_non_string_identity(runtime, character_id):
    with pytest.raises(TypeError):
        runtime.get_agent(character_id)


def test_runtime_exposes_no_legacy_character_object_graph(runtime):
    assert not hasattr(runtime, "character_runtimes")
    assert not hasattr(runtime, "agent_registry")
    assert not hasattr(runtime, "get_character_runtime")


def test_initialization_failure_clears_global(runtime_dependencies):
    kwargs = runtime_dependencies
    kwargs["config"]["character_registry"]["characters"]["miku"]["default_target"] = True
    runtime_module.set_agent_runtime(None)
    with pytest.raises(ValueError, match="Multiple default"):
        runtime_module.AgentRuntime(**kwargs)
    with pytest.raises(ValueError, match="not been initialized"):
        runtime_module.get_agent_runtime()
