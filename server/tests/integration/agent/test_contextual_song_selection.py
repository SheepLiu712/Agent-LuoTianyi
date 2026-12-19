"""情绪选歌经过真实处理器、歌曲资源和标签模型接口后形成演唱行动。"""

import json
import wave
from types import SimpleNamespace

import pytest

from src.agent.skills.expression.singing import SingingSkill
from src.world.learn_sing_songs.task import LearnSingSongsTask


class EmotionModels:
    def __init__(self):
        self.calls = []

    def register_llm_module(self, name, config):
        assert name == "song_emotion_tagger"
        return self

    async def generate_response(self, **kwargs):
        self.calls.append(kwargs)
        return '{"emotion_tags":["积极"]}'


def write_song(root, name, tags, *, sample=1, segment="副歌", description=""):
    folder = root / "songs" / name
    folder.mkdir(parents=True)
    # 使用真实 WAV 内容验证可播放时长；资源加载器沿用既有 mp3 文件命名约定。
    with wave.open(str(folder / f"{name}.mp3"), "wb") as audio:
        audio.setparams((1, 2, 8000, 0, "NONE", "not compressed"))
        audio.writeframes(sample.to_bytes(2, "little", signed=True) * 16000)
    (folder / f"{name}.lrc").write_text("[00:00.00]测试歌词", encoding="utf-8")
    config = folder / f"{name}.json"
    config.write_text(
        json.dumps(
            {
                "title": name,
                "description": description,
                "emotion_tags": tags,
                "segments": [
                    {
                        "description": segment,
                        "start_time": 0,
                        "end_time": 1,
                        "lyrics": [{"duration": 1, "content": f"{name}歌词"}],
                    }
                ],
            },
            ensure_ascii=False,
        ),
        encoding="utf-8",
    )
    return config


def singing(root, models):
    return SingingSkill(
        {
            "characters": {"luotianyi": {"resource_path": str(root)}},
            "song_emotion_tagger": {"llm": {"name": "emotion"}},
        },
        llm_service=models,
    )


@pytest.mark.asyncio
async def test_each_learned_song_is_tagged_before_its_fact_and_tags_survive_reload(tmp_path):
    configs = {name: write_song(tmp_path, name, []) for name in ("新歌甲", "新歌乙")}
    models = EmotionModels()
    songs = singing(tmp_path, models)
    world_resources = songs.learning_tasks().world_resources
    facts = []

    async def submit(fact):
        assert json.loads(configs[fact.song_id].read_text(encoding="utf-8"))["emotion_tags"] == ["积极"]
        facts.append(fact)
        return True

    async def get_world_stage(character_id):
        assert character_id == "luotianyi"
        return SimpleNamespace(fact_sink=SimpleNamespace(submit=submit))

    task = LearnSingSongsTask({}, character_id="luotianyi", singing_backend=world_resources)
    task.auto_song_learner = SimpleNamespace(
        check_qq_credential=lambda: True,
        try_learn_pending=lambda: SimpleNamespace(learned=list(configs), abandoned=[], awaiting=[]),
    )
    task.server_runtime = SimpleNamespace(
        get_world_stage=get_world_stage, agent_runtime=SimpleNamespace(default_character_id="luotianyi")
    )

    result = await task.run_once()

    assert result.ok and result.data["submitted_count"] == 2
    assert [fact.song_id for fact in facts] == list(configs)
    assert [call["mode"] for call in models.calls] == ["tag_song", "tag_song"]
    world_resources.reload_songs("luotianyi")
    for name in configs:
        metadata = world_resources.singing_manager["luotianyi"].get_song_metadata(name)
        assert metadata.emotion_tags == ["积极"]
