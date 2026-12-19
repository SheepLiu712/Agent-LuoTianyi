"""通过公开配置与真实共享技能装配验证语音开关，不替换技能选择接缝。"""

import json
import threading
from types import SimpleNamespace

import pytest

from src.agent.memory import Memory
from sqlalchemy import create_engine
from sqlalchemy.orm import sessionmaker
from support.reply_capabilities import offline_selection_config

from src.agent.skills import SharedSkills
from src.agent.skills.resources import SkillResources
from src.domain.character import CharacterProfile
from src.infrastructure.config.skills import SkillsConfig


def runtime_config(tmp_path):
    persona = tmp_path / "persona.json"
    persona.write_text(
        json.dumps({"character_name": "测试角色", "character_persona": "测试人格", "speaking_style": "自然"}),
        encoding="utf-8",
    )
    tones = tmp_path / "tones.json"
    tones.write_text("{}", encoding="utf-8")
    module = {"llm_module": {"llm": {"name": "test"}}}
    return {
        "skills": {
            "reply": module,
            "singing_selection": offline_selection_config(),
            "singing_decision": {"decision": {"name": "offline"}},
            "cognitive_maintenance": {"user_profile": module},
            "speaking": {"enabled": False},
            "singing": {"characters": {"luotianyi": {"resource_path": str(tmp_path / "songs")}}},
            "jargon_recognition": {
                "song_entity_linker": {
                    "songname_file": str(tmp_path / "song_names.txt"),
                    "lyric_file": str(tmp_path / "lyrics.txt"),
                }
            },
        }
    }, CharacterProfile(
        character_id="luotianyi",
        display_name="测试角色",
        memory_namespace="luotianyi",
        static_variables_file=str(persona),
        llm_tone_mapping_file=str(tones),
    )


@pytest.mark.parametrize("value", [0, 1, None, "false", [], {}])
def test_runtime_skill_config_rejects_non_boolean_speaking_enabled(tmp_path, value):
    config, _ = runtime_config(tmp_path)
    config["skills"]["speaking"]["enabled"] = value

    with pytest.raises(TypeError, match=r"agent_runtime.skills.speaking.enabled"):
        SkillsConfig.from_runtime(config)


@pytest.mark.asyncio
async def test_shared_skills_disabled_speaking_never_constructs_tts_resources(tmp_path, monkeypatch):
    from src.agent.skills.expression.speaking import skill as speaking_module

    def forbidden(*args, **kwargs):
        pytest.fail("disabled shared speaking must not construct a TTS backend or stream")

    monkeypatch.setattr(speaking_module, "SpeechBackend", forbidden)
    monkeypatch.setattr(speaking_module, "AsyncTTS", forbidden)
    config, profile = runtime_config(tmp_path)
    assert config["skills"]["speaking"] == {"enabled": False}
    assert not (tmp_path / "tts").exists()
    engine = create_engine(f"sqlite:///{tmp_path / 'memory.sqlite'}")
    sessions = sessionmaker(bind=engine)
    # 模型端口仅注册测试模型；没有替换 SharedSkills 或 SpeakingSkill。
    database = SimpleNamespace(open_sql_session=sessions)
    models = SimpleNamespace(
        register_decision_module=lambda *args: object(),
        register_llm_module=lambda *args, **kwargs: SimpleNamespace(
            params={},
            prompt_template=SimpleNamespace(get_variables=list),
        ),
    )
    skills = None
    try:
        skills = SharedSkills(
            SkillsConfig.from_runtime(config),
            resources=SkillResources(
                llm_service=models,
                database=database,
                media_resolver=None,
                characters={"luotianyi": profile},
                chat_memory=Memory(character_ids=frozenset({"luotianyi"})),
            ),
        )
        assert skills.speaking.enabled is False
        assert not skills.speaking.supports_call_audio("luotianyi")
        await skills.stop()
        await skills.stop()
        skills.abort_initialization()
    finally:
        if skills is not None:
            await skills.stop()
        engine.dispose()


@pytest.mark.asyncio
@pytest.mark.parametrize("failure", [None, "memory", "speech", "library"])
async def test_runtime_starts_speech_before_memory_and_publishes_only_after_readiness(tmp_path, monkeypatch, failure):
    from support.call_coherent_runtime import DeterministicLLMService, NoopMediaResolver
    from support.call_coherent_runtime import runtime_config as call_config

    from src.agent.skills.expression.speaking import backend
    from src.agent_runtime import agent_runtime
    from src.infrastructure.persistence.database import DatabaseManager

    events = []

    class Worker:
        def wait_ready(self):
            with pytest.raises(ValueError, match="not been initialized"):
                agent_runtime.get_agent_runtime()
            events.append("ready")
            if failure == "speech":
                raise RuntimeError("speech failed")

        def stop(self):
            events.append("stop")

    def launch(config, *, defer_ready):
        assert defer_ready
        events.append("launch")
        return SimpleNamespace(tts_server=Worker())

    original = agent_runtime.build_chat_memory
    load_library = agent_runtime.SingingBackend
    library_started = threading.Event()
    memory_started = threading.Event()

    def scan(*args, **kwargs):
        library_started.set()
        assert memory_started.wait(5)
        if failure == "library":
            raise RuntimeError("library failed")
        return load_library(*args, **kwargs)

    def load(*args, **kwargs):
        assert events == ["launch"]
        memory_started.set()
        assert library_started.wait(5)
        events.append("memory")
        if failure == "memory":
            raise RuntimeError("memory failed")
        return original(*args, **kwargs)

    monkeypatch.setattr(backend, "init_tts_module", launch)
    monkeypatch.setattr(agent_runtime, "build_chat_memory", load)
    monkeypatch.setattr(agent_runtime, "SingingBackend", scan)
    monkeypatch.setattr(agent_runtime, "_agent_runtime", None)
    database = DatabaseManager({"sql_db_folder": str(tmp_path), "sql_db_file": "startup.sqlite"})
    config = call_config(tmp_path)

    def start():
        return agent_runtime.AgentRuntime(
            config, DeterministicLLMService(), database, media_resolver=NoopMediaResolver()
        )

    try:
        if failure:
            with pytest.raises(RuntimeError, match=f"{failure} failed"):
                start()
            with pytest.raises(ValueError, match="not been initialized"):
                agent_runtime.get_agent_runtime()
        else:
            runtime = start()
            try:
                assert agent_runtime.get_agent_runtime() is runtime
            finally:
                await runtime.shutdown()
        expected = ["launch", "memory"]
        if failure not in ("memory", "library"):
            expected.append("ready")
        assert events == [*expected, "stop"]
    finally:
        await database.shutdown()
