"""用真实歌曲库和记忆索引验收世界任务提交。"""

from dataclasses import replace
from datetime import datetime, timedelta, timezone
from types import SimpleNamespace
from uuid import UUID
from zoneinfo import ZoneInfo

import pytest
from sqlalchemy.orm import Session
from support.skill_support import invocation

import src.domain.agent as d
from src.agent.handlers.stimulus.song_knowledge import SongKnowledgeHandler
from src.agent.memory.contracts import MemoryAccess, MemoryConflictError, MemoryQuery
from src.agent.skills.memory_write import MemoryWriteSkill
from src.infrastructure.persistence.song_knowledge import Song
from src.world.get_new_songs.daily_new_song_fetcher import _fetch_candidate, _song_exists
from src.world.get_new_songs.vcpedia_fetcher import VCPediaFetcher
from tests.integration.persistence.test_memory_v1_write import songs_backend  # noqa: F401

SONG_NAME = "新歌"
LYRIC_KEYWORDS = ("一句歌词", "两句歌词")


def candidate(song_name=SONG_NAME, introduction="一首歌的介绍"):
    return d.SongKnowledgeCandidate(
        song_name=song_name,
        uploader="UP主",
        singers=("歌手A", "歌手B"),
        introduction=introduction,
        lyrics="歌词正文",
        lyric_keywords=LYRIC_KEYWORDS,
    )


def source_ref():
    return d.SourceRef(source_id="vcpedia")


def world_request(fact):
    now = datetime(2026, 9, 15, tzinfo=timezone.utc)
    snapshot = d.WorldInteractionSnapshot(
        interaction_id="wi",
        interaction_revision=1,
        user_id=None,
        pending_stimuli=(fact,),
        now=now,
        timezone=ZoneInfo("UTC"),
        supported_outputs=frozenset(),
        world_id="default",
        world_revision=0,
        activity_id=None,
        activity_revision=None,
        planning_cycle_id=None,
        schedule_revision=0,
    )
    return d.HandleStimulusRequest(
        request_id="wr",
        stimulus=fact,
        interaction=snapshot,
        cancellation=d.CancellationToken(),
    )


def discovered(song_name=SONG_NAME):
    now = datetime(2026, 9, 15, tzinfo=timezone.utc)
    return d.SongKnowledgeDiscovered(
        stimulus_id="sk1",
        schema_version=1,
        occurred_at=now,
        source=d.StimulusSource.WORLD,
        target_character_ids=("luotianyi",),
        user_id=None,
        ephemeral=False,
        source_ref=source_ref(),
        external_song_id=song_name,
        revision=7,
        candidate=candidate(song_name=song_name),
        fetched_at=now,
    )


def writer(memory):
    return MemoryWriteSkill(
        {"llm_module": {}},
        llm_service=SimpleNamespace(register_llm_module=lambda *args: None),
        memory_store=SimpleNamespace(sql_session_factory=None),
        vector_store=None,
        characters=("luotianyi",),
        memory=memory,
    )


async def test_handler_commits_once_for_repeated_collection(songs_backend, tmp_path):
    memory, _, embedder, song_db = songs_backend
    handler = SongKnowledgeHandler(writer(memory))
    fact = discovered()
    plans = SimpleNamespace(context=SimpleNamespace(identity=invocation(user_id=None)))
    for value in (
        fact,
        replace(fact, revision=8, external_song_id=f" {SONG_NAME} ", fetched_at=fact.fetched_at + timedelta(days=1)),
    ):
        report = await handler.handle(world_request(value), plans)
        assert report.request_status is d.HandlingRequestStatus.COMPLETED
        assert report.consumed_pending_stimulus_ids == ("sk1",)
        assert report.emitted_plan_ids == ()
    with Session(song_db) as session:
        song = session.query(Song).one()
        assert UUID(song.uuid).version == 5
        assert song.lyrics == fact.candidate.lyrics
        assert song.lyric_keywords == list(LYRIC_KEYWORDS)
        assert _song_exists(session, fact.candidate.song_name)
    assert len(embedder.calls) == 1
    assert not list(tmp_path.glob("song*keywords.txt"))


async def test_existing_uuid_is_kept_and_source_key_distinguishes_new_songs(songs_backend):
    memory, _, _, song_db = songs_backend
    skill = writer(memory)
    with Session(song_db) as session:
        session.add(
            Song(
                uuid="existing-id",
                name=SONG_NAME,
                safe_name=SONG_NAME,
                introduction=candidate().introduction,
                lyrics=candidate().lyrics,
                uploader=candidate().uploader,
                singers=",".join(candidate().singers),
            )
        )
        session.commit()
    fact = discovered()
    with pytest.raises(MemoryConflictError):
        await skill.write_song(invocation(user_id=None), replace(fact, candidate=candidate(introduction="变更介绍")))
    original = await skill.write_song(invocation(user_id=None), fact)
    assert await skill.write_song(invocation(user_id=None), replace(fact, revision=9)) == replace(
        original, status="unchanged"
    )
    exact = MemoryQuery("", fact.fetched_at, "UTC", ("public",), song_id="existing-id")
    result = await memory.search(MemoryAccess("luotianyi", "u"), exact, max_candidates=1)
    assert result.items[0].object.ref == original.object_ref
    with pytest.raises(MemoryConflictError):
        await skill.write_song(invocation(user_id=None), replace(fact, candidate=candidate(introduction="变更介绍")))
    other_source = replace(
        fact,
        source_ref=d.SourceRef(source_id="other"),
        candidate=candidate(introduction="同名不同的作品"),
    )
    other = await skill.write_song(invocation(user_id=None), other_source)
    assert other.object_ref != original.object_ref
    assert await skill.write_song(invocation(user_id=None), other_source) == replace(other, status="unchanged")
    with Session(song_db) as session:
        rows = {song.uuid: (song.introduction, song.source_key) for song in session.query(Song)}
    assert rows["existing-id"][0] == candidate().introduction
    other_uuid = next(key for key in rows if key != "existing-id")
    assert UUID(other_uuid).version == 5
    assert rows[other_uuid] == ("同名不同的作品", other_uuid)
    assert rows["existing-id"][1] not in (None, other_uuid)
    assert await skill.write_song(invocation(user_id=None), fact) == replace(original, status="unchanged")
    one = await skill.write_song(invocation(user_id=None), discovered("同名的新歌"))
    two = await skill.write_song(
        invocation(user_id=None), replace(discovered("同名的新歌"), source_ref=d.SourceRef(source_id="other"))
    )
    assert one.object_ref != two.object_ref


async def test_fetcher_selected_lyrics_are_committed_through_memory(monkeypatch, tmp_path, songs_backend):
    import src.world.get_new_songs.vcpedia_fetcher as fetcher_module

    source = (
        "{{VOCALOID Songbox|演唱=洛天依}}\n== 简介 ==\n独立的歌曲简介。\n== 歌词 ==\n"
        "<poem>第一版部分{{未知|未提取内容}}</poem>"
        "<poem>第二版的完整歌词\n第二版的重复副歌\n第二版的重复副歌</poem>"
    )
    monkeypatch.setattr(fetcher_module, "fetch_wikitext", lambda *args: source)
    fetcher = VCPediaFetcher(
        {"activated": True, "use_llm": False, "merge_rendered_fragments": False, "data_dir": str(tmp_path / "cache")}
    )
    fetched = _fetch_candidate(fetcher, SONG_NAME)
    assert fetched is not None
    memory, _, _, song_db = songs_backend
    material = d.SongKnowledgeCandidate(
        song_name=fetched.song_name,
        uploader=fetched.uploader or None,
        singers=fetched.singers,
        introduction=fetched.introduction,
        lyrics=fetched.lyrics,
        lyric_keywords=fetched.lyric_keywords,
    )
    await writer(memory).write_song(invocation(user_id=None), replace(discovered(), candidate=material))
    with Session(song_db) as session:
        song = session.query(Song).one()
        assert song.lyrics == "第二版的完整歌词\n第二版的重复副歌\n第二版的重复副歌"
        assert song.lyric_keywords == list(fetched.lyric_keywords)


def test_blank_introduction_is_rejected_by_the_domain_type():
    for blank in ("", "   "):
        with pytest.raises(d.InvalidStimulusError):
            candidate(introduction=blank)
