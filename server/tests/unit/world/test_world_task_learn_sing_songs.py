import asyncio
import json
import os
import subprocess
import sys
import wave
from pathlib import Path
from types import SimpleNamespace

import pytest

import src.domain.agent as d
from src.agent.skills.expression.singing import WishlistManager
from src.world.learn_sing_songs.auto_song_learner import AutoSongLearner
from src.world.learn_sing_songs.qq_music_credential_refresh_task import (
    QQMusicCredentialRefreshTask,
)
from src.world.learn_sing_songs.song_learner.src.pipeline import download_qq_song
from src.world.learn_sing_songs.song_learner.src.pipeline.download_qq_song import (
    get_song_singer_names,
    longest_common_subsequence_length,
    rank_songs_by_title,
    title_matches,
    validate_song_singers,
)
from src.world.learn_sing_songs.song_learner.src.pipeline.download_qq_song import (
    safe_name as qq_safe_name,
)
from src.world.learn_sing_songs.task import LearnSingSongsTask


class FakeEventStore:
    def __init__(self):
        self.events = []

    async def add_event(self, event):
        self.events.append(event)
        return "event-id"


def _write_playable_song_output(song_dir: Path, song_name: str) -> None:
    song_dir.mkdir(parents=True, exist_ok=True)
    with wave.open(str(song_dir / f"{song_name}.mp3"), "wb") as audio:
        audio.setnchannels(1)
        audio.setsampwidth(2)
        audio.setframerate(8000)
        audio.writeframes(b"\x01\x00" * 16000)
    (song_dir / f"{song_name}.lrc").write_text("[00:00.00]歌词", encoding="utf-8")
    (song_dir / f"{song_name}.json").write_text(
        json.dumps(
            {
                "title": song_name,
                "segments": [{"description": "唱段", "start_time": 0, "end_time": 1, "lyrics": []}],
            },
            ensure_ascii=False,
        ),
        encoding="utf-8",
    )


def test_auto_song_learner_does_not_mark_invalid_segments_as_learned(monkeypatch, tmp_path):
    monkeypatch.setattr(AutoSongLearner, "_check_songlearner_models", lambda self: True)
    monkeypatch.setattr(AutoSongLearner, "_validate_qq_credential", lambda self: True)
    monkeypatch.chdir(tmp_path)
    wishlist = WishlistManager(
        str(tmp_path / "music" / "metadata.json"),
        SimpleNamespace(info=lambda *_: None, warning=lambda *_: None),
    )
    wishlist.add("坏歌")
    learner = AutoSongLearner({}, "洛天依", wishlist, resource_path=tmp_path / "music")
    song_dir = learner.songs_dir / "坏歌"
    _write_playable_song_output(song_dir, "坏歌")
    config_path = song_dir / "坏歌.json"
    config = json.loads(config_path.read_text(encoding="utf-8"))
    config["segments"][0]["start_time"] = 2.1
    config["segments"][0]["end_time"] = 3
    config_path.write_text(json.dumps(config, ensure_ascii=False), encoding="utf-8")

    assert learner._get_existing_song_names() == set()
    assert learner._finalize_song("坏歌", "坏歌", song_dir) is None
    assert wishlist.wished_songs["坏歌"].status == "awaiting_audio"
    assert wishlist.recently_learned == []
    assert not (tmp_path / "data" / "plugin_scheduler" / "newly_learned_songs.json").exists()


def test_auto_song_learner_returns_new_song_without_unused_notification_file(monkeypatch, tmp_path):
    monkeypatch.setattr(AutoSongLearner, "_check_songlearner_models", lambda self: True)
    monkeypatch.setattr(AutoSongLearner, "_validate_qq_credential", lambda self: True)
    monkeypatch.chdir(tmp_path)
    wishlist = WishlistManager(
        str(tmp_path / "music" / "metadata.json"),
        SimpleNamespace(info=lambda *_: None, warning=lambda *_: None),
    )
    wishlist.add("新歌")
    learner = AutoSongLearner({}, "洛天依", wishlist, resource_path=tmp_path / "music")

    def learn_one(name):
        song_dir = learner.songs_dir / name
        _write_playable_song_output(song_dir, name)
        return learner._finalize_song(name, name, song_dir)

    monkeypatch.setattr(learner, "_try_learn_one", learn_one)

    result = learner.try_learn_pending()

    assert result.learned == ["新歌"]
    assert not (tmp_path / "data" / "plugin_scheduler" / "newly_learned_songs.json").exists()


def test_qq_song_singer_validation_accepts_only_luo_tianyi():
    song = {"singer": [{"name": "洛天依"}]}

    assert get_song_singer_names(song) == ["洛天依"]
    assert validate_song_singers(song) == (True, "")


def test_qq_song_singer_validation_rejects_known_duet():
    song = {"singer": [{"name": "洛天依"}, {"name": "乐正绫"}]}

    valid, reason = validate_song_singers(song)

    assert valid is False
    assert "乐正绫" in reason


def test_qq_song_singer_validation_allows_unknown_singer():
    song = {"singer": [{"name": "洛天依"}, {"name": "未知歌手"}]}

    assert validate_song_singers(song) == (True, "")


def test_qq_song_singer_validation_rejects_missing_singer():
    valid, reason = validate_song_singers({})

    assert valid is False
    assert reason == "歌手信息为空"


def test_qq_download_rejects_duet_before_creating_output(monkeypatch, tmp_path):
    monkeypatch.setattr(
        download_qq_song,
        "qq_search_songs",
        lambda *_args, **_kwargs: [
            {
                "title": "合唱歌曲",
                "mid": "song-mid",
                "singer": [{"name": "洛天依"}, {"name": "言和"}],
            }
        ],
    )
    output_dir = tmp_path / "songs"

    with pytest.raises(RuntimeError, match="言和"):
        download_qq_song.download_song_and_lyric(
            "合唱歌曲",
            output_dir=output_dir,
            no_auto_login=True,
        )

    assert not output_dir.exists()


def test_qq_credential_refreshes_when_server_reports_expired(monkeypatch, tmp_path):
    now = int(download_qq_song.time.time())
    credential_file = tmp_path / "qq_music_credential.json"
    saved = {
        "musicid": 123,
        "musickey": "old-key",
        "refresh_key": "refresh-key",
        "refresh_token": "refresh-token",
        "access_token": "access-token",
        "login_type": 2,
        "musickey_create_time": now,
        "key_expires_in": 259200,
    }
    credential_file.write_text(json.dumps(saved), encoding="utf-8")
    calls = []
    check_results = iter((True, False))

    class FakeCredential:
        def __init__(self, data):
            self.data = dict(data)

        @classmethod
        def model_validate(cls, data):
            return cls(data)

        def model_dump(self, **_kwargs):
            return dict(self.data)

    class FakeClient:
        def __init__(self, credential=None, **_kwargs):
            self.credential = credential
            self.login = self

        async def __aenter__(self):
            return self

        async def __aexit__(self, *_args):
            return None

        async def check_expired(self, _credential):
            calls.append("check")
            return next(check_results)

        async def refresh_credential(self, _credential):
            calls.append("refresh")
            return FakeCredential(
                {
                    "musicid": 123,
                    "musickey": "new-key",
                    "musickey_create_time": now + 1,
                    "key_expires_in": 259200,
                }
            )

    monkeypatch.setattr(download_qq_song, "QQ_SDK_AVAILABLE", True)
    monkeypatch.setattr(
        download_qq_song,
        "QQ_SDK",
        {"Credential": FakeCredential, "Client": FakeClient},
    )

    refreshed = download_qq_song.ensure_fresh_credential(
        credential_file,
        refresh_before_seconds=86400,
    )

    assert calls == ["check", "refresh", "check"]
    assert refreshed["musickey"] == "new-key"
    assert refreshed["refresh_token"] == "refresh-token"
    persisted = json.loads(credential_file.read_text(encoding="utf-8"))
    assert persisted == refreshed


def test_qq_credential_refreshes_before_local_expiry(monkeypatch, tmp_path):
    now = int(download_qq_song.time.time())
    credential_file = tmp_path / "qq_music_credential.json"
    credential_file.write_text(
        json.dumps(
            {
                "musicid": 123,
                "musickey": "old-key",
                "refresh_key": "refresh-key",
                "refresh_token": "refresh-token",
                "login_type": 2,
                "musickey_create_time": now - 100,
                "key_expires_in": 200,
            }
        ),
        encoding="utf-8",
    )
    calls = []

    class FakeCredential:
        def __init__(self, data):
            self.data = dict(data)

        @classmethod
        def model_validate(cls, data):
            return cls(data)

        def model_dump(self, **_kwargs):
            return dict(self.data)

    class FakeClient:
        def __init__(self, credential=None, **_kwargs):
            self.credential = credential
            self.login = self

        async def __aenter__(self):
            return self

        async def __aexit__(self, *_args):
            return None

        async def check_expired(self, _credential):
            calls.append("check")
            return False

        async def refresh_credential(self, _credential):
            calls.append("refresh")
            return FakeCredential(
                {
                    "musicid": 123,
                    "musickey": "new-key",
                    "musickey_create_time": now,
                    "key_expires_in": 259200,
                }
            )

    monkeypatch.setattr(download_qq_song, "QQ_SDK_AVAILABLE", True)
    monkeypatch.setattr(
        download_qq_song,
        "QQ_SDK",
        {"Credential": FakeCredential, "Client": FakeClient},
    )

    async def ensure_from_running_loop():
        return download_qq_song.ensure_fresh_credential(
            credential_file,
            refresh_before_seconds=3600,
            check_remote=False,
        )

    refreshed = asyncio.run(ensure_from_running_loop())

    assert calls == ["refresh", "check"]
    assert refreshed["musickey"] == "new-key"


def test_qq_download_refreshes_and_retries_after_sdk_rejects_credential(monkeypatch, tmp_path):
    credential_file = tmp_path / "qq_music_credential.json"
    monkeypatch.setattr(
        download_qq_song,
        "qq_search_songs",
        lambda *_args, **_kwargs: [{"title": "Song A", "mid": "song-mid", "singer": [{"name": "洛天依"}]}],
    )
    monkeypatch.setattr(download_qq_song, "qq_fetch_mp3_url", lambda *_args, **_kwargs: "")
    monkeypatch.setattr(download_qq_song, "load_saved_credential", lambda *_args, **_kwargs: {"musicid": 123})
    monkeypatch.setattr(download_qq_song, "qq_fetch_lyric", lambda *_args, **_kwargs: "[00:00.00]歌词")

    refresh_calls = []

    def fake_ensure(_credential_file, **kwargs):
        refresh_calls.append(bool(kwargs.get("force_refresh", False)))
        return {"musicid": 123, "musickey": "new" if kwargs.get("force_refresh") else "old"}

    sdk_calls = []

    def fake_sdk_fetch(_songmid, credential):
        sdk_calls.append(credential["musickey"])
        if len(sdk_calls) == 1:
            raise download_qq_song.QQMusicCredentialError("expired")
        return "https://example.test/song.mp3"

    monkeypatch.setattr(download_qq_song, "ensure_fresh_credential", fake_ensure)
    monkeypatch.setattr(download_qq_song, "qq_fetch_mp3_url_by_sdk", fake_sdk_fetch)
    monkeypatch.setattr(
        download_qq_song,
        "download_song_file",
        lambda _url, target, **_kwargs: target.write_bytes(b"mp3"),
    )

    safe_song_name, mp3_path, _ = download_qq_song.download_song_and_lyric(
        "Song A",
        output_dir=tmp_path / "songs",
        credential_file=credential_file,
        no_auto_login=True,
    )

    assert safe_song_name == "Song A"
    assert mp3_path.exists()
    assert refresh_calls == [False, True]
    assert sdk_calls == ["old", "new"]


def test_learn_sing_songs_initialize_sets_event_store_and_learner(monkeypatch):
    task = LearnSingSongsTask({})
    from src.infrastructure.models.service import LLMService

    learner = SimpleNamespace(prompt_file=Path(__file__).parents[3] / "res/agent/prompts/song_segmentation_prompt.json")
    service = LLMService(
        {
            "available_llms": {
                "qwen3.8-flash": {
                    "model": "qwen3.8-flash",
                    "api_type": "openai",
                    "api_key": "test",
                    "base_url": "https://example.invalid",
                }
            }
        }
    )
    monkeypatch.setattr(task, "_build_auto_song_learner", lambda: learner)
    event_store = object()
    runtime = SimpleNamespace(
        database_manager=SimpleNamespace(event_store=event_store),
        agent_runtime=SimpleNamespace(default_character_id="luotianyi"),
    )

    runtime.llm_service = service
    task.initialize(runtime)
    assert learner.segmentation is service.llm_modules["luotianyi_song_segmentation"]

    assert task.server_runtime is runtime
    assert task.event_store is event_store
    assert task.auto_song_learner is learner
    assert not hasattr(task, "character_runtime")


def test_learn_sing_songs_build_learner_skips_without_wishlist():
    task = LearnSingSongsTask(
        {},
        singing_manager=SimpleNamespace(resource_path="music"),
    )

    learner = task._build_auto_song_learner()

    assert learner is None
    assert "wishlist" in task._init_error


def test_learn_sing_songs_build_learner_uses_manager_resource_path(monkeypatch, tmp_path):
    monkeypatch.setattr(AutoSongLearner, "_check_songlearner_models", lambda self: True)
    monkeypatch.setattr(AutoSongLearner, "_validate_qq_credential", lambda self: True)
    monkeypatch.chdir(Path(__file__).resolve().parents[3])

    wishlist = WishlistManager(
        str(tmp_path / "metadata.json"),
        SimpleNamespace(info=lambda *_: None, warning=lambda *_: None),
    )
    manager = SimpleNamespace(
        wishlist=wishlist,
        resource_path=tmp_path / "character_music",
        character_name="初音未来",
    )
    task = LearnSingSongsTask(
        {"songlearner_resource_dir": str(tmp_path / "song_learner_res")},
        singing_manager=manager,
    )

    learner = task._build_auto_song_learner()

    assert learner is not None
    assert learner.resource_path == tmp_path / "character_music"
    assert learner.character_name == "初音未来"


def test_learn_sing_songs_run_once_skips_without_learner():
    task = LearnSingSongsTask({})
    task._init_error = "missing learner"

    result = asyncio.run(task.run_once())

    assert result.ok is True
    assert result.skipped is True
    assert result.message == "missing learner"


def test_learn_sing_songs_run_once_records_result_without_learned():
    learner = SimpleNamespace(
        check_qq_credential=lambda: True,
        try_learn_pending=lambda: SimpleNamespace(learned=[], abandoned=["A"], awaiting=["B"]),
    )
    task = LearnSingSongsTask({})
    task.auto_song_learner = learner

    result = asyncio.run(task.run_once())

    assert result.ok is True
    assert result.data["credential_ok"] is True
    assert result.data["learned"] == []
    assert result.data["abandoned"] == ["A"]
    assert result.data["awaiting"] == ["B"]


def test_learn_sing_songs_run_once_writes_event_for_learned_songs():
    learner = SimpleNamespace(
        check_qq_credential=lambda: True,
        try_learn_pending=lambda: SimpleNamespace(learned=["Song A", "Song B"], abandoned=[], awaiting=[]),
    )
    event_store = FakeEventStore()
    task = LearnSingSongsTask({})
    task.auto_song_learner = learner
    task.event_store = event_store

    result = asyncio.run(task.run_once())

    assert result.ok is True
    assert result.data["credential_ok"] is True
    assert event_store.events
    event = event_store.events[0]
    assert event["character"] == "luotianyi"
    assert event["event_type"] == "new_song"
    assert event["source"] == "world_song_learner"
    assert "Song A" in event["description"]


def test_learn_sing_songs_run_once_does_not_start_with_unrefreshable_credential():
    calls = []
    learner = SimpleNamespace(
        check_qq_credential=lambda: False,
        try_learn_pending=lambda: calls.append("started"),
    )
    task = LearnSingSongsTask({})
    task.auto_song_learner = learner

    result = asyncio.run(task.run_once())

    assert result.ok is True
    assert result.skipped is True
    assert result.data["credential_ok"] is False
    assert calls == []


def test_qq_music_credential_refresh_task_deduplicates_shared_file(tmp_path):
    credential_file = tmp_path / "qq_music_credential.json"
    refresh_calls = []

    def make_learn_task(character_id):
        learner = SimpleNamespace(
            _credential_file=credential_file,
            check_qq_credential=lambda: refresh_calls.append(character_id) or True,
        )
        return SimpleNamespace(character_id=character_id, auto_song_learner=learner)

    task = QQMusicCredentialRefreshTask(
        [make_learn_task("luotianyi"), make_learn_task("miku")],
        {
            "clock_config": {
                "type": "interval",
                "params": {"interval_seconds": 3600, "run_immediately": True},
            }
        },
    )
    task.initialize(SimpleNamespace())

    result = task.run_once()

    assert result.ok is True
    assert result.data["credential_count"] == 1
    assert refresh_calls == ["luotianyi"]
    assert task.get_task_name() == "qq_music_credential_refresh"
    assert task.get_task_type() == "interval"
    assert task.get_task_params() == {"interval_seconds": 3600, "run_immediately": True}


def test_qq_music_credential_refresh_defaults_to_six_hours_immediate():
    task = QQMusicCredentialRefreshTask([])

    assert task.get_task_type() == "interval"
    assert task.get_task_params() == {"interval_seconds": 21600, "run_immediately": True}


def test_qq_music_credential_refresh_skips_without_initialized_credential():
    learner = SimpleNamespace(_credential_file=None, check_qq_credential=lambda: True)
    task = QQMusicCredentialRefreshTask([SimpleNamespace(character_id="luotianyi", auto_song_learner=learner)])
    task.initialize(SimpleNamespace())

    result = task.run_once()

    assert result.ok is True
    assert result.skipped is True
    assert result.data["credential_count"] == 0
    assert "no initialized" in result.message


def test_qq_music_credential_refresh_reports_failed_characters_and_count(tmp_path):
    def make(character_id, filename, ok):
        learner = SimpleNamespace(
            _credential_file=tmp_path / filename,
            check_qq_credential=lambda: ok,
        )
        return SimpleNamespace(character_id=character_id, auto_song_learner=learner)

    task = QQMusicCredentialRefreshTask(
        [
            make("luotianyi", "a.json", True),
            make("miku", "b.json", False),
        ]
    )
    task.initialize(SimpleNamespace())

    result = task.run_once()

    assert result.ok is False
    assert result.data["credential_count"] == 2
    assert result.data["failed_characters"] == ["miku"]


def test_qq_music_credential_refresh_success_counts_distinct_files(tmp_path):
    def make(character_id, filename):
        learner = SimpleNamespace(
            _credential_file=tmp_path / filename,
            check_qq_credential=lambda: True,
        )
        return SimpleNamespace(character_id=character_id, auto_song_learner=learner)

    task = QQMusicCredentialRefreshTask([make("luotianyi", "a.json"), make("miku", "b.json")])
    task.initialize(SimpleNamespace())

    result = task.run_once()

    assert result.ok is True
    assert result.skipped is False
    assert result.data["credential_count"] == 2


def test_qq_music_credential_refresh_requires_dependencies_and_stays_mechanical():
    task = QQMusicCredentialRefreshTask([])
    with pytest.raises(RuntimeError):
        task.ensure_dependencies()
    task.initialize(SimpleNamespace())
    with pytest.raises(RuntimeError):
        task.ensure_dependencies()
    assert not hasattr(task, "agent_runtime")


def test_learn_sing_songs_run_once_reloads_singing_library_for_learned_songs():
    learner = SimpleNamespace(
        check_qq_credential=lambda: True,
        try_learn_pending=lambda: SimpleNamespace(learned=["Song A"], abandoned=[], awaiting=[]),
    )
    calls = []
    singing = SimpleNamespace(reload_songs=lambda character_id: calls.append(character_id))
    task = LearnSingSongsTask({}, character_id="luotianyi", singing_backend=singing)
    task.auto_song_learner = learner
    task.server_runtime = SimpleNamespace()

    result = asyncio.run(task.run_once())

    assert result.ok is True
    assert calls == ["luotianyi"]


class FakeFactSink:
    def __init__(self, accept=True):
        self.facts = []
        self.accept = accept

    async def submit(self, fact):
        self.facts.append(fact)
        return self.accept


def fact_sink_runtime(sink, *, character_id="luotianyi"):
    async def get_world_stage(character_id=None, world_id=None):
        return SimpleNamespace(fact_sink=sink)

    return SimpleNamespace(
        agent_runtime=SimpleNamespace(
            default_character_id=character_id,
        ),
        get_world_stage=get_world_stage,
    )


def test_learn_sing_songs_submits_song_learned_facts():
    learner = SimpleNamespace(
        check_qq_credential=lambda: True,
        try_learn_pending=lambda: SimpleNamespace(learned=["Song A"], abandoned=[], awaiting=[]),
    )
    sink = FakeFactSink()
    task = LearnSingSongsTask({}, character_id="luotianyi")
    task.auto_song_learner = learner
    task.server_runtime = fact_sink_runtime(sink)

    result = asyncio.run(task.run_once())

    assert result.ok is True
    assert result.data["submitted_count"] == 1
    assert len(sink.facts) == 1
    fact = sink.facts[0]
    assert isinstance(fact, d.SongLearned)
    assert fact.song_id == "Song A"
    assert fact.source is d.StimulusSource.WORLD
    assert fact.user_id is None
    assert fact.target_character_ids == ("luotianyi",)
    assert fact.learning_job_id.startswith("luotianyi:")
    assert fact.completed_at.tzinfo is not None


def test_learn_sing_songs_deduplicates_learned_songs_before_side_effects():
    learner = SimpleNamespace(
        check_qq_credential=lambda: True,
        try_learn_pending=lambda: SimpleNamespace(
            learned=["Song A", "song a", "Song B", "Song A"],
            abandoned=[],
            awaiting=[],
        ),
    )
    event_store = FakeEventStore()
    sink = FakeFactSink()
    task = LearnSingSongsTask({}, character_id="luotianyi")
    task.auto_song_learner = learner
    task.event_store = event_store
    task.server_runtime = fact_sink_runtime(sink)

    result = asyncio.run(task.run_once())

    assert result.data["learned"] == ["Song A", "Song B"]
    assert [fact.song_id for fact in sink.facts] == ["Song A", "Song B"]
    assert result.data["submitted_count"] == 2
    assert event_store.events[0]["description"] == "Song A、Song B"


def test_learn_sing_songs_already_learned_wins_over_learned_result():
    learner = SimpleNamespace(
        check_qq_credential=lambda: True,
        try_learn_pending=lambda: SimpleNamespace(
            learned=["Song A"],
            already_learned=["song a"],
            abandoned=[],
            awaiting=[],
        ),
    )
    sink = FakeFactSink()
    task = LearnSingSongsTask({})
    task.auto_song_learner = learner
    task.server_runtime = fact_sink_runtime(sink)

    result = asyncio.run(task.run_once())

    assert result.data["learned"] == []
    assert result.data["already_learned"] == ["song a"]
    assert result.data["submitted_count"] == 0
    assert sink.facts == []


def test_learn_sing_songs_write_learned_event_skips_without_store():
    task = LearnSingSongsTask({})

    import asyncio

    asyncio.run(task._write_learned_event(["Song A"]))


def test_auto_song_learner_builds_child_pythonpath(monkeypatch, tmp_path):
    monkeypatch.setattr(AutoSongLearner, "_check_songlearner_models", lambda self: True)
    monkeypatch.setattr(AutoSongLearner, "_validate_qq_credential", lambda self: True)
    monkeypatch.chdir(Path(__file__).resolve().parents[3])

    wishlist = WishlistManager(
        str(tmp_path / "metadata.json"), SimpleNamespace(info=lambda *_: None, warning=lambda *_: None)
    )
    learner = AutoSongLearner(
        {
            "songlearner_resource_dir": str(tmp_path / "song_learner_res"),
        },
        "洛天依",
        wishlist,
        resource_path=tmp_path / "music",
    )

    env = learner._build_songlearner_env()
    pythonpath_parts = env["PYTHONPATH"].split(os.pathsep)

    assert learner.resource_path == tmp_path / "music"
    assert str(Path(__file__).resolve().parents[3]) in pythonpath_parts
    assert str(learner.songlearner_dir / "src") in pythonpath_parts
    assert pythonpath_parts[:2] == [
        str(learner.songlearner_dir / "src"),
        str(Path(__file__).resolve().parents[3]),
    ]
    assert env["TEST_SONGS_DIR"] == str(learner.songs_dir)
    assert env["SONGLEARNER_RESOURCE_DIR"] == str(learner.songlearner_resource_dir)


def test_auto_song_learner_formats_structured_failure(monkeypatch, tmp_path):
    monkeypatch.setattr(AutoSongLearner, "_check_songlearner_models", lambda self: True)
    monkeypatch.setattr(AutoSongLearner, "_validate_qq_credential", lambda self: True)
    monkeypatch.chdir(Path(__file__).resolve().parents[3])

    wishlist = WishlistManager(
        str(tmp_path / "metadata.json"), SimpleNamespace(info=lambda *_: None, warning=lambda *_: None)
    )
    learner = AutoSongLearner(
        {
            "songlearner_resource_dir": str(tmp_path / "song_learner_res"),
        },
        "洛天依",
        wishlist,
        resource_path=tmp_path / "music",
    )
    proc = subprocess.CompletedProcess(
        args=[],
        returncode=40,
        stderr="[SONGLEARNER_ERROR] code=SL040 exit_code=40 step=clean_audio message=清洗后音频不存在\n",
    )

    assert learner._format_songlearner_failure(proc) == "SL040 clean_audio: 清洗后音频不存在 (exit_code=40)"


def test_auto_song_learner_passes_singer_name_to_workflow(monkeypatch, tmp_path):
    monkeypatch.setattr(AutoSongLearner, "_check_songlearner_models", lambda self: True)
    monkeypatch.setattr(AutoSongLearner, "_validate_qq_credential", lambda self: True)
    monkeypatch.chdir(Path(__file__).resolve().parents[3])

    wishlist = WishlistManager(
        str(tmp_path / "metadata.json"), SimpleNamespace(info=lambda *_: None, warning=lambda *_: None)
    )
    wishlist.add("Song A")
    learner = AutoSongLearner(
        {
            "songlearner_dir": str(tmp_path / "song_learner"),
            "songlearner_resource_dir": str(tmp_path / "song_learner_res"),
            "qq_credential_file": str(tmp_path / "config" / "qq_music_credential.json"),
        },
        "初音未来",
        wishlist,
        resource_path=tmp_path / "music",
    )
    runner = learner.songlearner_dir / "run_song_workflow.py"
    runner.parent.mkdir(parents=True)
    runner.write_text("print('ok')", encoding="utf-8")
    captured = {}

    def fake_run(args, **kwargs):
        captured["args"] = args
        captured["kwargs"] = kwargs
        return subprocess.CompletedProcess(args=args, returncode=0, stdout="", stderr="")

    monkeypatch.setattr(subprocess, "run", fake_run)
    sl_output = learner.songs_dir / "Song A"
    _write_playable_song_output(sl_output, "Song A")

    assert learner._learn_via_songlearner("Song A") == "Song A"
    assert "--singer_name" in captured["args"]
    assert captured["args"][captured["args"].index("--singer_name") + 1] == "初音未来"
    assert "--credential_file" in captured["args"]
    assert captured["args"][captured["args"].index("--credential_file") + 1] == str(learner._credential_file)
    assert "--no_auto_login" in captured["args"]
    assert captured["kwargs"]["env"]["SONGLEARNER_QQ_CREDENTIAL_FILE"] == str(learner._credential_file)
    metadata = json.loads((tmp_path / "metadata.json").read_text(encoding="utf-8"))
    assert "songa" not in metadata["wished_songs"]
    assert "songa" in metadata["recently_learned"]


def test_auto_song_learner_records_redirected_wish_and_learned_target(monkeypatch, tmp_path):
    monkeypatch.setattr(AutoSongLearner, "_check_songlearner_models", lambda self: True)
    monkeypatch.setattr(AutoSongLearner, "_validate_qq_credential", lambda self: True)
    monkeypatch.chdir(Path(__file__).resolve().parents[3])

    wishlist = WishlistManager(
        str(tmp_path / "metadata.json"), SimpleNamespace(info=lambda *_: None, warning=lambda *_: None)
    )
    wishlist.add("海")
    learner = AutoSongLearner(
        {
            "songlearner_dir": str(tmp_path / "song_learner"),
            "songlearner_resource_dir": str(tmp_path / "song_learner_res"),
            "qq_credential_file": str(tmp_path / "config" / "qq_music_credential.json"),
        },
        "洛天依",
        wishlist,
        resource_path=tmp_path / "music",
    )
    runner = learner.songlearner_dir / "run_song_workflow.py"
    runner.parent.mkdir(parents=True)
    runner.write_text("print('ok')", encoding="utf-8")

    redirected_name = "想和你迎着台风去看海"

    def fake_run(args, **kwargs):
        return subprocess.CompletedProcess(
            args=args,
            returncode=0,
            stdout=(
                "[REDIRECT] requested_song_name=海 actual_song_name=想和你迎着台风去看海\n"
                "[RESULT] song_name: 想和你迎着台风去看海\n"
            ),
            stderr="",
        )

    monkeypatch.setattr(subprocess, "run", fake_run)
    sl_output = learner.songs_dir / redirected_name
    _write_playable_song_output(sl_output, redirected_name)

    assert learner._learn_via_songlearner("海") == redirected_name

    metadata = json.loads((tmp_path / "metadata.json").read_text(encoding="utf-8"))
    original = metadata["wished_songs"]["海"]
    assert original["status"] == "redirected"
    assert original["redirected_to"] == redirected_name
    assert original["redirected_unified_name"] == redirected_name
    assert original["redirected_status"] == "learned"
    assert redirected_name in metadata["recently_learned"]
    assert (learner.songs_dir / redirected_name).exists()
    assert not (learner.songs_dir / "海").exists()


def test_run_song_workflow_maps_credential_error(monkeypatch, tmp_path):
    from src.world.learn_sing_songs.song_learner import run_song_workflow

    def fail_download(**_kwargs):
        raise run_song_workflow.download_qq_song.QQMusicCredentialError("credential expired")

    monkeypatch.setattr(run_song_workflow, "download_song_and_lyric", fail_download)
    monkeypatch.setattr(
        sys,
        "argv",
        [
            "run_song_workflow.py",
            "Song A",
            "--output_dir",
            str(tmp_path / "songs"),
            "--resource_root",
            str(tmp_path / "resource"),
            "--credential_file",
            str(tmp_path / "config" / "qq_music_credential.json"),
            "--no_auto_login",
        ],
    )

    try:
        run_song_workflow.main()
    except run_song_workflow.SongWorkflowError as exc:
        assert exc.exit_code == 21
        assert exc.error_code == "SL021"
        assert exc.step == "qq_credential"
        assert "credential expired" in str(exc)
    else:
        raise AssertionError("Expected credential error to be mapped to SL021")


def _patch_song_workflow_after_download(monkeypatch, run_song_workflow):
    def fake_clean_audio_file(*, output_dir, final_stem_name, **_kwargs):
        cleaned = output_dir / f"{final_stem_name}.cleaned.mp3"
        inst = output_dir / f"{final_stem_name}.inst.mp3"
        cleaned.write_bytes(b"cleaned")
        inst.write_bytes(b"inst")
        return cleaned, inst

    monkeypatch.setattr(run_song_workflow, "clean_audio_file", fake_clean_audio_file)
    monkeypatch.setattr(
        run_song_workflow,
        "generate_boundary_inst",
        lambda song_dir: (song_dir / "boundary_inst.txt").write_text("boundary", encoding="utf-8"),
    )
    monkeypatch.setattr(
        run_song_workflow,
        "generate_clear_lrc",
        lambda song_dir: (song_dir / "song.clear.lrc").write_text("clear", encoding="utf-8"),
    )
    monkeypatch.setattr(
        run_song_workflow,
        "generate_llm_lrc",
        lambda song_dir, **_kwargs: (song_dir / "song.llm.lrc").write_text("llm", encoding="utf-8"),
    )
    monkeypatch.setattr(
        run_song_workflow,
        "generate_song_json",
        lambda song_dir: (song_dir / "song.json").write_text("{}", encoding="utf-8"),
    )
    monkeypatch.setattr(run_song_workflow, "validate_output_files", lambda **_kwargs: None)


def test_run_song_workflow_downloads_new_song_in_temp_dir(monkeypatch, tmp_path):
    from src.world.learn_sing_songs.song_learner import run_song_workflow

    output_dir = tmp_path / "songs"
    captured = {}

    def fake_download(*, output_dir, **_kwargs):
        temporary_output_dir = Path(output_dir)
        captured["output_dir"] = temporary_output_dir
        assert not (output_dir_root / "Requested Song").exists()
        source_dir = temporary_output_dir / "Actual Song"
        source_dir.mkdir(parents=True)
        mp3 = source_dir / "Actual Song.mp3"
        lrc = source_dir / "Actual Song.lrc"
        mp3.write_bytes(b"mp3")
        lrc.write_text("[00:00.00]歌词", encoding="utf-8")
        return "Actual Song", mp3, lrc

    output_dir_root = output_dir
    monkeypatch.setattr(run_song_workflow, "download_song_and_lyric", fake_download)
    _patch_song_workflow_after_download(monkeypatch, run_song_workflow)
    monkeypatch.setattr(
        sys,
        "argv",
        [
            "run_song_workflow.py",
            "Requested Song",
            "--output_dir",
            str(output_dir),
            "--resource_root",
            str(tmp_path / "resource"),
        ],
    )

    run_song_workflow.main()

    assert captured["output_dir"].parent == output_dir
    assert not (output_dir / "Requested Song").exists()
    assert (output_dir / "Actual Song" / "Actual Song.mp3").exists()
    assert (output_dir / "Actual Song" / "Actual Song.lrc").exists()
    assert not any(path.name.startswith(".Requested Song.") for path in output_dir.iterdir())


def test_run_song_workflow_removes_temp_dir_when_new_download_fails(monkeypatch, tmp_path):
    from src.world.learn_sing_songs.song_learner import run_song_workflow

    output_dir = tmp_path / "songs"

    def fail_download(*, output_dir, **_kwargs):
        partial_dir = Path(output_dir) / "Requested Song"
        partial_dir.mkdir(parents=True)
        (partial_dir / "Requested Song.mp3").write_bytes(b"partial")
        raise RuntimeError("download failed")

    monkeypatch.setattr(run_song_workflow, "download_song_and_lyric", fail_download)
    monkeypatch.setattr(
        sys,
        "argv",
        [
            "run_song_workflow.py",
            "Requested Song",
            "--output_dir",
            str(output_dir),
            "--resource_root",
            str(tmp_path / "resource"),
        ],
    )

    with pytest.raises(run_song_workflow.SongWorkflowError) as exc_info:
        run_song_workflow.main()

    assert exc_info.value.exit_code == 20
    assert output_dir.exists()
    assert not (output_dir / "Requested Song").exists()
    assert list(output_dir.iterdir()) == []


def test_run_song_workflow_resumes_existing_target_dir(monkeypatch, tmp_path):
    from src.world.learn_sing_songs.song_learner import run_song_workflow

    output_dir = tmp_path / "songs"
    target_dir = output_dir / "Existing Song"
    target_dir.mkdir(parents=True)
    (target_dir / "Existing Song.mp3").write_bytes(b"mp3")
    (target_dir / "Existing Song.lrc").write_text("[00:00.00]歌词", encoding="utf-8")
    status = run_song_workflow.WorkflowStatus(target_dir)
    status.mark_completed("download_song")

    def fail_if_download_called(**_kwargs):
        raise AssertionError("已有目录且 download_song 已完成时不应重新下载")

    monkeypatch.setattr(run_song_workflow, "download_song_and_lyric", fail_if_download_called)
    _patch_song_workflow_after_download(monkeypatch, run_song_workflow)
    monkeypatch.setattr(
        sys,
        "argv",
        [
            "run_song_workflow.py",
            "Existing Song",
            "--output_dir",
            str(output_dir),
            "--resource_root",
            str(tmp_path / "resource"),
        ],
    )

    run_song_workflow.main()

    assert (target_dir / "workflow_status.json").exists()
    assert not any(path.name.startswith(".Existing Song.") for path in output_dir.iterdir())


def test_wishlist_sync_existing_songs_removes_wished_song(tmp_path):
    logger = SimpleNamespace(info=lambda *_: None, warning=lambda *_: None)
    wishlist = WishlistManager(str(tmp_path / "metadata.json"), logger)
    wishlist.add("HelloByeDays")

    wishlist.sync_existing_songs({"HelloByeDays"})

    metadata = json.loads((tmp_path / "metadata.json").read_text(encoding="utf-8"))
    assert "hellobyedays" not in metadata["wished_songs"]
    assert "hellobyedays" in metadata["recently_learned"]


def test_wishlist_load_prunes_legacy_learned_entries(tmp_path):
    metadata_path = tmp_path / "metadata.json"
    metadata_path.write_text(
        json.dumps(
            {
                "wished_songs": {
                    "oldlearned": {
                        "safe_name": "Old Learned",
                        "unified_name": "oldlearned",
                        "status": "learned",
                    },
                    "stillpending": {
                        "safe_name": "Still Pending",
                        "unified_name": "stillpending",
                        "status": "pending",
                    },
                },
                "recently_learned": [],
            },
            ensure_ascii=False,
        ),
        encoding="utf-8",
    )
    logger = SimpleNamespace(info=lambda *_: None, warning=lambda *_: None)

    wishlist = WishlistManager(str(metadata_path), logger)

    assert "oldlearned" not in wishlist.wished_songs
    assert "stillpending" in wishlist.wished_songs
    metadata = json.loads(metadata_path.read_text(encoding="utf-8"))
    assert "oldlearned" not in metadata["wished_songs"]
    assert "oldlearned" in metadata["recently_learned"]


def test_songlearner_safe_name_strips_trailing_spaces():
    assert qq_safe_name("虚拟歌舞《戏游九州》 ") == "虚拟歌舞《戏游九州》"


def test_songlearner_title_ranking_prefers_exact_but_allows_redirect():
    songs = [
        {"title": "虚拟歌舞《戏游九州》"},
        {"title": "恋爱色魔法"},
    ]
    ranked = rank_songs_by_title(songs, "恋爱色魔法")

    assert ranked[0]["title"] == "恋爱色魔法"
    assert qq_safe_name("想和你迎着台风去看海（Live版）") == "想和你迎着台风去看海"


def test_songlearner_title_matching_accepts_long_common_subsequence():
    assert longest_common_subsequence_length("星河入梦", "星光入梦") == 3
    assert title_matches({"title": "星光入梦"}, "星河入梦") is True
    assert title_matches({"title": "我的悲伤是水做的"}, "Style") is False
    assert title_matches({}, "告死鸟") is False


def test_songlearner_title_ranking_excludes_unrelated_candidates():
    songs = [
        {"title": "我的悲伤是水做的"},
        {"title": "告死鸟"},
        {"title": "告死鸟（Live版）"},
    ]

    ranked = rank_songs_by_title(songs, "告死鸟")

    assert [song["title"] for song in ranked] == ["告死鸟", "告死鸟（Live版）"]


@pytest.mark.parametrize(
    "requested_name",
    [
        "我的灵魂是个哑巴",
        "Xterfusion",
        "anmianqu",
        "庸俗救星",
        "云端的悄悄话",
        "The Fox (What Does the Fox Say?)",
        "桃花笑",
        "星愿",
        "new_song",
        "monolought",
        "并不喜欢吃鱼",
        "豪庭喵",
        "光与影的未来",
        "汽水一样冒泡泡的歌",
        "Style",
    ],
)
def test_songlearner_rejects_titles_from_duplicate_water_sorrow_incident(
    requested_name,
):
    assert title_matches({"title": "我的悲伤是水做的"}, requested_name) is False


def test_songlearner_does_not_try_unrelated_candidates_after_matching_download_failure(monkeypatch, tmp_path):
    songs = [
        {"title": "下等马", "mid": "bad-mid", "singer": [{"name": "洛天依"}]},
        {"title": "告死鸟", "mid": "target-mid", "singer": [{"name": "洛天依"}]},
    ]
    monkeypatch.setattr(download_qq_song, "qq_search_songs", lambda *_args, **_kwargs: songs)
    monkeypatch.setattr(download_qq_song, "qq_fetch_mp3_url", lambda *_args, **_kwargs: "")
    monkeypatch.setattr(download_qq_song, "load_saved_credential", lambda *_args, **_kwargs: None)
    monkeypatch.setattr(download_qq_song, "ensure_qr_login", lambda *_args, **_kwargs: {})
    monkeypatch.setattr(download_qq_song, "qq_fetch_mp3_url_by_sdk", lambda *_args, **_kwargs: "")

    try:
        download_qq_song.download_song_and_lyric(
            "告死鸟",
            output_dir=tmp_path,
            credential_file=tmp_path / "credential.json",
        )
    except RuntimeError as exc:
        message = str(exc)
        assert "匹配到 告死鸟" in message
        assert "告死鸟: 登录后仍未获取到可下载链接" in message
        assert "下等马" not in message
    else:
        raise AssertionError("Expected matching candidate download failure")


def test_download_song_and_lyric_uses_qq_redirected_title(monkeypatch, tmp_path):
    songs = [
        {"title": "想和你迎着台风去看海（Live版）", "mid": "target-mid", "singer": [{"name": "洛天依"}]},
    ]
    monkeypatch.setattr(download_qq_song, "qq_search_songs", lambda *_args, **_kwargs: songs)
    monkeypatch.setattr(download_qq_song, "qq_fetch_mp3_url", lambda *_args, **_kwargs: "https://example.test/song.mp3")
    monkeypatch.setattr(download_qq_song, "load_saved_credential", lambda *_args, **_kwargs: None)
    monkeypatch.setattr(download_qq_song, "qq_fetch_lyric", lambda *_args, **_kwargs: "[00:00.00]海风")

    def fake_download(url, target, **_kwargs):
        target.write_bytes(b"mp3")

    monkeypatch.setattr(download_qq_song, "download_song_file", fake_download)

    safe_song_name, mp3_path, lrc_path = download_qq_song.download_song_and_lyric(
        "海",
        output_dir=tmp_path,
        credential_file=tmp_path / "credential.json",
    )

    assert safe_song_name == "想和你迎着台风去看海"
    assert mp3_path == tmp_path / "想和你迎着台风去看海" / "想和你迎着台风去看海.mp3"
    assert lrc_path == tmp_path / "想和你迎着台风去看海" / "想和你迎着台风去看海.lrc"
    assert not (tmp_path / "海").exists()


def test_auto_song_learner_does_not_report_redirect_to_existing_song_as_new(
    monkeypatch,
    tmp_path,
):
    monkeypatch.setattr(AutoSongLearner, "_check_songlearner_models", lambda self: True)
    monkeypatch.setattr(AutoSongLearner, "_validate_qq_credential", lambda self: True)
    wishlist = WishlistManager(
        str(tmp_path / "music" / "metadata.json"),
        SimpleNamespace(info=lambda *_: None, warning=lambda *_: None),
    )
    wishlist.add("星河入梦")
    learner = AutoSongLearner(
        {"songlearner_resource_dir": str(tmp_path / "song_learner_res")},
        "洛天依",
        wishlist,
        resource_path=tmp_path / "music",
    )
    existing_name = "星光入梦"
    existing_dir = learner.songs_dir / existing_name
    _write_playable_song_output(existing_dir, existing_name)
    monkeypatch.setattr(learner, "_try_learn_one", lambda _name: existing_name)

    result = learner.try_learn_pending()

    assert result.learned == []
    assert result.already_learned == [existing_name]


@pytest.mark.parametrize("outcome", ["empty", "title_mismatch"])
def test_unmatched_song_stops_normally_and_does_not_retry(monkeypatch, tmp_path, capsys, outcome):
    from src.world.learn_sing_songs.song_learner import run_song_workflow

    module = run_song_workflow.download_qq_song
    songs = [] if outcome == "empty" else [{"title": "完全不同", "singer": [{"name": "洛天依"}]}]
    payload = {"code": 0, "request": {"code": 0, "data": {"body": {"song": {"list": songs}}}}}
    monkeypatch.setattr(
        module.requests, "post", lambda *a, **k: SimpleNamespace(raise_for_status=lambda: None, json=lambda: payload)
    )
    output = tmp_path / "outputs"
    monkeypatch.setattr(sys, "argv", ["run_song_workflow.py", "测试歌曲", "--output_dir", str(output)])
    run_song_workflow.main()
    captured = capsys.readouterr()
    assert "[SONGLEARNER_STOP]" in captured.out
    assert not captured.err
    assert list(output.iterdir()) == []

    monkeypatch.setattr(AutoSongLearner, "_check_songlearner_models", lambda self: True)
    monkeypatch.setattr(AutoSongLearner, "_validate_qq_credential", lambda self: True)
    wishlist = WishlistManager(str(tmp_path / "metadata.json"), SimpleNamespace(info=lambda *_: None))
    wishlist.add("测试歌曲")
    learner = AutoSongLearner({}, "洛天依", wishlist, resource_path=tmp_path / "music")
    errors = []
    learner.logger = SimpleNamespace(info=lambda *_: None, warning=errors.append, error=errors.append)
    monkeypatch.setattr(subprocess, "run", lambda *a, **k: subprocess.CompletedProcess([], 0, captured.out, ""))
    result = learner.try_learn_pending()
    assert result.abandoned == ["测试歌曲"]
    assert not result.learned and not result.awaiting and not errors
    restored = WishlistManager(str(tmp_path / "metadata.json"), learner.logger)
    assert restored.get_pending() == []
    assert restored.wished_songs["测试歌曲"].failure_reason
    assert learner.try_learn_pending().abandoned == []


@pytest.mark.parametrize(
    "payload",
    [
        {"code": 1},
        {"code": 0, "request": {"code": 2001}},
        {"code": 0, "request": {"code": 0, "data": {}}},
    ],
)
def test_search_failure_is_not_reported_as_song_absent(monkeypatch, payload):
    monkeypatch.setattr(
        download_qq_song.requests,
        "post",
        lambda *a, **k: SimpleNamespace(raise_for_status=lambda: None, json=lambda: payload),
    )
    with pytest.raises(RuntimeError):
        download_qq_song.qq_search_songs("测试歌曲")


def test_wishlist_removes_slashes_before_persisting(tmp_path):
    logger = SimpleNamespace(info=lambda *_: None)
    path = str(tmp_path / "metadata.json")
    wishlist = WishlistManager(path, logger)
    assert wishlist.add("1/10000的光芒")
    assert not wishlist.add("110000的光芒")
    assert not wishlist.add("/\\")
    restored = WishlistManager(path, logger)
    assert [entry.safe_name for entry in restored.get_pending()] == ["110000的光芒"]


@pytest.mark.parametrize("failure", [None, "SL070", "SL091"])
def test_song_workflow_resumes_with_managed_segmentation(monkeypatch, tmp_path, failure):
    from src.world.learn_sing_songs.song_learner.src.pipeline import make_llm_lrc
    from src.world.learn_sing_songs.song_learner.src.pipeline.workflow_status import WorkflowStatus

    monkeypatch.setattr(AutoSongLearner, "_check_songlearner_models", lambda self: True)
    monkeypatch.setattr(AutoSongLearner, "_validate_qq_credential", lambda self: True)
    wishlist = WishlistManager(
        str(tmp_path / "metadata.json"), SimpleNamespace(info=lambda *_: None, warning=lambda *_: None)
    )
    wishlist.add("星光")
    learner = AutoSongLearner(
        {"work_dir": str(tmp_path / "work"), "qq_credential_file": str(tmp_path / "credential.json")},
        "洛天依",
        wishlist,
        resource_path=tmp_path,
    )
    directory = learner.songs_dir / "星光"
    _write_playable_song_output(directory, "星光")
    (directory / "星光.json").unlink()
    (directory / "星光.cleaned.mp3").write_bytes((directory / "星光.mp3").read_bytes())
    (directory / "星光.inst.mp3").touch()
    (directory / "boundary_inst.txt").touch()
    (directory / "星光.clear.lrc").write_text("歌词", encoding="utf8")
    status = WorkflowStatus(directory)
    for step in ("download_song", "clean_audio", "generate_boundary", "generate_clear_lrc"):
        status.mark_completed(step)
    calls = []

    async def segment(*, lyrics, call):
        calls.append(lyrics)
        if failure == "SL091":
            monkeypatch.setattr(make_llm_lrc, "time", SimpleNamespace(monotonic=lambda: float("inf")))
        return "" if failure == "SL070" else lyrics

    learner.segmentation = SimpleNamespace(generate_response=segment)
    result = learner._learn_via_songlearner("星光")
    assert calls == ["歌词"]
    assert WorkflowStatus(directory).is_completed("generate_llm_lrc") is (not failure)
    if failure:
        assert result is None
        assert not (directory / "星光.llm.lrc").exists()
        assert failure in (tmp_path / "metadata.json").read_text("utf8")
    else:
        assert result == "星光"
        assert json.loads((directory / "星光.json").read_text("utf8"))["segments"]
        assert learner._learn_via_songlearner("星光") == "星光"
        assert calls == ["歌词"]


def test_standalone_song_segmentation_uses_instance_interface_without_decision_service(tmp_path, monkeypatch):
    from src.world.learn_sing_songs.song_learner.src.pipeline.make_llm_lrc import standalone_module

    config = {
        "world": {"auto_song_learner": {"llm_module": {"llm": {"name": "local-test"}, "prompt_name": "custom"}}},
        "llm_service": {
            "available_llms": {
                "local-test": {
                    "model": "local-test",
                    "api_type": "openai",
                    "api_key": "test",
                    "base_url": "https://example.invalid",
                }
            },
            "available_decision_models": {"offline": {"endpoint": ""}},
        },
    }
    monkeypatch.setenv("AGENTLUO_CONFIG_DIR", str(tmp_path))
    (tmp_path / "config.json").write_text(json.dumps(config), encoding="utf8")
    prompt = tmp_path / "custom.json"
    prompt.write_text(json.dumps({"prompt": "分段 {{ lyrics }}"}), encoding="utf8")
    module = standalone_module(prompt)
    assert module.llm_client.model == "local-test"
    assert module.prompt_template.render(lyrics="晚风") == [{"role": "user", "content": "分段 晚风"}]
