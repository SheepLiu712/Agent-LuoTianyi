"""门面契约的离线装配：真实 AgentRuntime，替换旧业务依赖及向量存储。"""

import json
from types import SimpleNamespace

import pytest
import pytest_asyncio
from sqlalchemy import create_engine
from sqlalchemy.orm import sessionmaker

from src.agent.skills import facade as skills_module
from src.agent_runtime import agent_runtime as runtime_module
from support.reply_capabilities import offline_selection_config


class Dependency:
    def __init__(self, *args, **kwargs):
        pass

    def ensure_dependencies(self):
        pass


class ReplyGenerator(Dependency):
    character_name = "测试角色"
    character_persona = "测试人格"
    speaking_style = "自然"

    async def generate(self, **kwargs):
        return ()


class VectorStore:
    enabled = True

    def __init__(self):
        self.close_calls = 0

    def close(self):
        self.close_calls += 1


@pytest.fixture
def runtime_dependencies(monkeypatch, tmp_path):
    engine = create_engine(f"sqlite:///{tmp_path / 'agent-ledger.sqlite'}")
    sessions = sessionmaker(bind=engine)
    store = VectorStore()
    monkeypatch.setattr(runtime_module, "get_vector_store", lambda: store)
    monkeypatch.setattr(runtime_module, "clear_vector_store", lambda expected: True)
    monkeypatch.setattr(skills_module, "AgentMemory", Dependency)
    persona = tmp_path / "persona.json"
    persona.write_text(
        json.dumps(
            {
                "character_name": "测试角色",
                "character_persona": "测试人格",
                "speaking_style": "自然",
            }
        ),
        encoding="utf-8",
    )
    tones = tmp_path / "tones.json"
    tones.write_text("{}", encoding="utf-8")
    profile = {"static_variables_file": str(persona), "llm_tone_mapping_file": str(tones)}
    previous = runtime_module._agent_runtime
    config = {
        "skills": {
            "singing_selection": offline_selection_config(),
            "reply": {"llm_module": {"llm": {"name": "test"}}},
            "memory_write": {"llm_module": {"llm": {"name": "test"}}},
            "cognitive_maintenance": {"user_profile": {"llm_module": {"llm": {"name": "test"}}}},
            "singing": {
                "characters": {
                    "luotianyi": {"resource_path": str(tmp_path / "sing-luotianyi")},
                    "miku": {"resource_path": str(tmp_path / "sing-miku")},
                }
            },
        },
        "character_registry": {
            "characters": {
                "luotianyi": profile | {"default_target": True},
                "miku": dict(profile),
                "disabled": profile | {"enabled": False},
            }
        },
    }
    yield {
        "config": config,
        "llm_service": SimpleNamespace(
            register_decision_module=lambda *args: object(),
            register_llm_module=lambda *args, **kwargs: SimpleNamespace(
                params={},
                prompt_template=SimpleNamespace(get_variables=list, render=lambda **values: str(values)),
            ),
            register_vlm_module=lambda *args: SimpleNamespace(generate_response=None),
            register_audio_model_module=lambda *args: SimpleNamespace(generate_response=None),
        ),
        "media_resolver": SimpleNamespace(
            resolve=lambda media_ref, **kwargs: None,
            ensure_dependencies=lambda: None,
        ),
        "database_manager": SimpleNamespace(
            event_store=object(),
            open_sql_session=sessions,
            conversation_service=object(),
            memory_store=SimpleNamespace(sql_session_factory=sessions),
        ),
    }, store
    runtime_module.set_agent_runtime(previous)
    engine.dispose()


@pytest_asyncio.fixture
async def runtime(runtime_dependencies):
    kwargs, _ = runtime_dependencies
    instance = runtime_module.AgentRuntime(**kwargs)
    try:
        yield instance
    finally:
        await instance.shutdown()
