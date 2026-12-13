"""综合快照迁移和运维入口的 SQLite／Chroma 验收。"""

import asyncio
import json
import os
import sqlite3
import subprocess
import sys
from contextlib import closing
from dataclasses import replace
from datetime import date, timedelta
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path
from types import SimpleNamespace

import chromadb
import pytest
from chromadb.config import Settings
from sqlalchemy import URL, create_engine

from src.agent.memory import Memory, MemorySearchConfig
from src.agent.memory.contracts import MemoryAccess, MemoryIndexNotReadyError, MemoryQuery
from src.agent_runtime.chat_memory import build_chat_memory
from src.application.memory_migration import MigrationSources, build, preflight, verify
from src.application.memory_migration.sources import (
    ensure_isolated,
    file_hash,
    read_sql,
    rows,
    sqlite_info,
    sqlite_sidecars,
)
from src.infrastructure.persistence.memory.chroma_index import ChromaMemoryIndex, IndexConfig
from src.infrastructure.persistence.memory.chunking import SONG_WINDOWS
from src.infrastructure.persistence.memory.errors import IndexConfigurationConflict
from src.infrastructure.persistence.memory.store import MemoryStore
from src.infrastructure.persistence.song_knowledge import SongRows, migrate_song_database, open_song_database
from tests.integration.persistence.test_memory_v1_write import NOW, round_input, song_input

CONFIG = IndexConfig("offline-test", 2, "migration-test", chunker_version=SONG_WINDOWS)
ACCESS = MemoryAccess("luotianyi", "user-1")
WHEN = NOW.isoformat()
LYRICS = "答辩今天一起歌唱" * 90
OLD_LYRICS = "原有歌词保持身份" * 90


class Embeddings:
    model = CONFIG.embedding_model

    def __init__(self, fail_at=None):
        self.calls = 0
        self.fail_at = fail_at

    async def aembed_documents(self, texts):
        self.calls += 1
        if self.calls == self.fail_at:
            raise RuntimeError("embedding interrupted")
        return [[1.0, 0.0] for _ in texts]


def make_table(db, table, records):
    columns = list(dict.fromkeys(key for row in records for key in row))
    db.execute(f'CREATE TABLE "{table}" ({",".join(chr(34) + key + chr(34) for key in columns)})')
    for item in records:
        db.execute(
            f'INSERT INTO "{table}" VALUES ({",".join("?" for _ in columns)})',
            [
                json.dumps(item[c], ensure_ascii=False) if isinstance(item.get(c), (dict, list)) else item.get(c)
                for c in columns
            ],
        )


def message(identity, text, author="user", **extra):
    return dict(
        uuid=identity,
        user_id=ACCESS.user_id,
        character_id=ACCESS.character_id,
        source=author,
        type="text",
        content=text,
        timestamp=WHEN,
        **extra,
    )


def dynamic(identity, text, **extra):
    return dict(
        id=identity,
        author_id=ACCESS.character_id,
        author_type="agent",
        owner_user_id=ACCESS.user_id,
        status="published",
        memory_policy="candidate",
        created_at=WHEN,
        content=text,
        **extra,
    )


def create_dialogue(db):
    chat = [
        message("u", "用户答辩"),
        message("a", "角色回应", "agent"),
        message("loose", "无轮次旧记录"),
        message("call", "不能提取的通话总结"),
        message("external", "仅展示", meta_data={"_transfer_external": True}),
        message("history", "仅展示历史", meta_data={"_transfer_history_only": True}),
        message("proactive-a", "角色主动发言", "agent"),
    ]
    chat[3]["type"] = "call"
    make_table(db, "conversations", chat)
    materials = [
        {"message_id": "u", "speaker": "user", "speaker_id": ACCESS.user_id, "text": "用户答辩", "occurred_at": WHEN},
        {
            "message_id": "a",
            "speaker": "character",
            "speaker_id": ACCESS.character_id,
            "text": "角色回应",
            "occurred_at": WHEN,
        },
    ]
    proactive = [{**materials[1], "message_id": "proactive-a", "text": "角色主动发言"}]
    base = dict(
        user_id=ACCESS.user_id, character_id=ACCESS.character_id, occurred_at=WHEN, memory_write_state="pending"
    )
    make_table(
        db,
        "chat_rounds",
        [
            dict(base, round_id="round", kind="chat_round", status="interrupted", materials_json=materials),
            dict(base, round_id="proactive", kind="proactive", status="completed", materials_json=proactive),
        ],
    )


def create_old_memory(db):
    legacy = dict(
        id="old-fact",
        owner_character_id=ACCESS.character_id,
        subject_user_id=ACCESS.user_id,
        visibility="private",
        source="call",
        memory_type="user_fact",
        content="已接纳的通话答辩事实",
        created_at=WHEN,
        meta_data={"source_id": "old-call"},
    )
    make_table(db, "agent_memory_records", [legacy, dict(legacy, id="unknown", owner_character_id=None, meta_data={})])
    make_table(db, "memory_chunks", [dict(id="old-chunk", memory_record_id="old-fact", embedding_id="old-vec")])
    make_table(
        db,
        "memory_edges",
        [
            dict(id="edge", relation_type="contains", from_memory_id="old-fact", to_memory_id="unknown"),
        ],
    )
    make_table(
        db,
        "call_maintenance_batches",
        [
            dict(maintenance_id="old-batch", status="frozen", candidates=["旧候选不可写入"]),
        ],
    )
    make_table(
        db,
        "memory_records",
        [
            dict(uuid="deleted", user_id=ACCESS.user_id, content="已删除正文", created_at=WHEN),
        ],
    )
    make_table(
        db,
        "memory_update_records",
        [
            dict(
                update_cmd_uuid="delete",
                user_id=ACCESS.user_id,
                created_at=WHEN,
                update_command={"type": "v_delete", "uuid": "deleted"},
            ),
        ],
    )


def create_business(path):
    with closing(sqlite3.connect(path)) as db, db:
        make_table(db, "users", [dict(uuid=ACCESS.user_id, description="保留用户画像", preferences={"style": "brief"})])
        create_old_memory(db)
        create_dialogue(db)
        make_table(db, "dynamic_posts", [dynamic("post", "正式根帖", visibility="global")])
        make_table(
            db,
            "dynamic_comments",
            [
                dynamic("parent", "第一层评论", dynamic_id="post", parent_comment_id=None),
                dynamic("reply", "第二层评论", dynamic_id="post", parent_comment_id="parent"),
            ],
        )
        make_table(
            db,
            "citywalk_reports",
            [
                dict(report_id="report-a", event_id="event-a", summary="只有摘要", created_at=WHEN),
                dict(
                    report_id="report-b",
                    event_id="event-b",
                    event_cards=[
                        dict(material_key="view", observation="只有见闻", occurred_at=WHEN),
                    ],
                    created_at=WHEN,
                ),
            ],
        )


def create_songs(path):
    with closing(sqlite3.connect(path)) as db, db:
        db.execute(
            "CREATE TABLE songs (uuid VARCHAR PRIMARY KEY, name VARCHAR NOT NULL, safe_name VARCHAR NOT NULL,"
            " uploader VARCHAR, singers VARCHAR, introduction TEXT NOT NULL, lyrics TEXT NOT NULL)"
        )
        db.executemany(
            "INSERT INTO songs VALUES (?, ?, ?, ?, ?, ?, ?)",
            [
                ("s1", "同名歌曲", "同名歌曲", "上传者甲", "洛天依", "简介甲", LYRICS),
                ("s2", "同名歌曲", "同名歌曲", "上传者乙", "洛天依", "简介乙", "短歌词"),
            ],
        )


def create_vectors(path):
    client = chromadb.PersistentClient(path=str(path), settings=Settings(anonymized_telemetry=False))
    collection = client.create_collection("luotianyi_memory", embedding_function=None)
    collection.add(ids=["old-vec", "orphan"], embeddings=[[1.0, 0.0]] * 2)
    collection.add(
        ids=["valid-vector", "deleted"],
        embeddings=[[1.0, 0.0]] * 2,
        documents=["仅向量的答辩正文", "已删除正文"],
        metadatas=[{"owner_character_id": ACCESS.character_id, "user_id": ACCESS.user_id}] * 2,
    )
    return collection


@pytest.fixture
async def source_snapshot(tmp_path):
    business, songs, legacy = (tmp_path / name for name in ("source.sqlite", "song-source.sqlite", "legacy"))
    config, mapping, existing = (tmp_path / name for name in ("config.json", "mapping.json", "existing.sqlite"))
    legacy_config = {
        "agent_runtime": {
            "skills": {"explicit_memory_intent": {"phrases": ["请记住"]}, "memory_write": {}},
            "vector_store": {"embedding_model": {}},
        },
        "database": {"memory_store": {}},
    }
    config.write_text(json.dumps(legacy_config, ensure_ascii=False), encoding="utf-8")
    create_business(business)
    create_songs(songs)
    collection = create_vectors(legacy)
    source_index = tmp_path / "existing-index"
    sources = MigrationSources(
        business, songs, memory=existing, legacy_index=legacy, source_index=source_index, config=config
    )
    from src.infrastructure.persistence.memory.chroma_index import initialize_index
    from src.infrastructure.persistence.memory.schema import initialize_schema

    engine = create_engine(URL.create("sqlite", database=str(existing)))
    initialize_schema(engine)
    old_config = replace(CONFIG, chunker_version="whole-content-v1")
    index = initialize_index(source_index, old_config)
    migrate_song_database(songs)
    song_engine = open_song_database({"db_folder": str(tmp_path), "db_file": songs.name})
    try:
        memory = Memory(
            store=MemoryStore(engine=engine, embeddings=Embeddings(), vector_index=index, songs=SongRows(song_engine)),
            character_ids=frozenset({ACCESS.character_id}),
        )
        await memory.write(ACCESS, round_input())
        await memory.write(
            MemoryAccess(ACCESS.character_id, None), song_input(song_id="existing-song", lyrics=OLD_LYRICS)
        )
    finally:
        song_engine.dispose()
        engine.dispose()
    return sources, collection, mapping


def repair_sources(sources, collection, mapping):
    with closing(sqlite3.connect(sources.business)) as db, db:
        db.execute("DELETE FROM agent_memory_records WHERE id='unknown'")
        db.execute("DELETE FROM memory_edges")
        db.execute("UPDATE call_maintenance_batches SET status='completed'")
    collection.delete(ids=["orphan"])
    evidence = {
        key: {"source": "bilibili", "external_song_id": key, "evidence": f"存档页面 {key}"} for key in ("s1", "s2")
    }
    mapping.write_text(json.dumps({"songs": evidence}), encoding="utf-8")
    return replace(sources, mapping=mapping)


def sqlite_rows(path, table):
    with read_sql(path) as db:
        return rows(db, table)


def json_lines(path):
    return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()]


@pytest.mark.asyncio
async def test_reviewed_production_owners_and_published_reply_parent(source_snapshot, tmp_path):
    sources, collection, mapping = source_snapshot
    sources = repair_sources(sources, collection, mapping)
    owner, user = ACCESS.character_id, ACCESS.user_id
    evidence = json.loads(mapping.read_text(encoding="utf-8"))
    claim = {"character_id": owner, "evidence": "核对学歌任务和实例角色"}
    evidence["legacy_character_memory_ids"] = {"old-fact": claim}
    evidence["legacy_user_vectors"] = {"personal": dict(claim, user_id=user)}
    mapping.write_text(json.dumps(evidence), encoding="utf-8")
    sources.config.write_text(json.dumps({"legacy_character_memory_ids": {owner: ["old-fact"]}}), encoding="utf-8")
    collection.add(ids=["personal"], embeddings=[[1.0, 0.0]], documents=["个人经历"], metadatas=[{"user_id": user}])
    with closing(sqlite3.connect(sources.business)) as db, db:
        db.execute("UPDATE dynamic_posts SET memory_policy='disabled'")
        db.execute(
            "UPDATE agent_memory_records SET subject_user_id=?,content='学歌成功',memory_type='interaction_event'",
            (owner,),
        )
        command = {"type": "write_event_memory", "uuid": "old-vec", "content": "学歌成功"}
        db.execute("INSERT INTO memory_update_records VALUES (?,?,?,?)", ("learn", owner, WHEN, json.dumps(command)))
    work, target = tmp_path / "work", tmp_path / "target"
    await build(sources, CONFIG, work, target, Embeddings(), character_id=owner, offline=True)
    assert verify(sources, CONFIG, work, target, character_id=owner)["replies"] == 2
    nodes = {row["content"]: row for row in sqlite_rows(target / "memory.sqlite", "agent_memory_records")}
    assert nodes["学歌成功"]["visibility"] == "character_private"
    assert nodes["学歌成功"]["subject_user_id"] is None
    assert nodes["个人经历"]["subject_user_id"] == user
    assert nodes["个人经历"]["visibility"] in ("user_character_private", "user_private")
    evidence["legacy_user_vectors"]["personal"]["user_id"] = "other"
    mapping.write_text(json.dumps(evidence), encoding="utf-8")
    assert not preflight(sources, CONFIG, work, character_id=owner)["can_build"]
    assert any(
        row["source_id"] == "personal" and row["code"] == "unknown_ownership"
        for row in json_lines(work / "issues.jsonl")
    )
    evidence["legacy_user_vectors"]["personal"]["user_id"] = user
    mapping.write_text(json.dumps(evidence), encoding="utf-8")
    with closing(sqlite3.connect(sources.business)) as db, db:
        db.execute("UPDATE memory_update_records SET user_id=? WHERE update_cmd_uuid='learn'", (user,))
        db.execute("UPDATE dynamic_posts SET author_type='user', author_id=?", (user,))
    assert not preflight(sources, CONFIG, work, character_id=owner)["can_build"]
    assert {"target_conflict", "inaccessible_reply"} <= {r["code"] for r in json_lines(work / "issues.jsonl")}


@pytest.mark.asyncio
async def test_preflight_build_repeat_and_verify(source_snapshot, tmp_path):
    sources, collection, mapping = source_snapshot
    work, target = tmp_path / "work", tmp_path / "target"
    originals = [sources.business, sources.songs, sources.memory, sources.legacy_index / "chroma.sqlite3"]
    before = [file_hash(path) for path in originals]
    options = {"character_id": ACCESS.character_id}
    summary = preflight(sources, CONFIG, work, **options)
    assert not summary["can_build"]
    report = json_lines(work / "issues.jsonl")
    assert {r["code"] for r in report} == {
        "unknown_ownership",
        "ambiguous_song",
        "unknown_edge",
        "unfinished_maintenance",
        "orphan_vector",
    }
    assert all(
        {candidate["uuid"] for candidate in issue["related"]["candidates"]} == {"s1", "s2"}
        for issue in report
        if issue["code"] == "ambiguous_song"
    )
    plan = json.loads((work / "plan.json").read_text(encoding="utf-8"))
    dispositions = {item["path"]: item["disposition"] for item in plan["legacy_configuration"]}
    assert dispositions.keys() == {
        "agent_runtime.skills.explicit_memory_intent",
        "agent_runtime.skills.memory_write",
        "agent_runtime.vector_store",
        "agent_runtime.vector_store.embedding_model",
        "database.memory_store",
    }
    assert all(dispositions.values())
    assert [file_hash(path) for path in originals] == before
    with pytest.raises(ValueError, match="issues.jsonl"):
        await build(sources, CONFIG, work, target, Embeddings(), offline=True, **options)
    assert not target.exists()
    sources = repair_sources(sources, collection, mapping)
    before = [file_hash(path) for path in originals]
    assert preflight(sources, CONFIG, work, **options)["can_build"]
    assert (await build(sources, CONFIG, work, target, Embeddings(), offline=True, **options))["new_contents"] > 0
    repeat = Embeddings()
    assert set((await build(sources, CONFIG, work, target, repeat, offline=True, **options)).values()) == {0}
    assert repeat.calls == 0
    checked = verify(sources, CONFIG, work, target, **options)
    assert checked["unresolved_records"] == 0
    assert checked["replies"] == 2
    assert checked["fragments"] == checked["bm25_ready"] == checked["vector_ready"] > checked["contents"]
    assert [file_hash(path) for path in originals] == before
    check_migrated_rows(target, sources)
    reopened = open_runtime_memory(target, target / "songs.sqlite")
    await check_search_recovered(reopened.record_store, reopened, migrated_query())


def check_migrated_rows(target, sources):
    nodes = sqlite_rows(target / "memory.sqlite", "agent_memory_records")
    by_text = {node["content"]: node for node in nodes}
    assert set(by_text).issuperset(
        {"用户答辩", "角色回应", "无轮次旧记录", "已接纳的通话答辩事实", "只有摘要", "只有见闻"}
    )
    assert by_text["已接纳的通话答辩事实"]["id"] == "old-fact"
    assert by_text["无轮次旧记录"]["content_kind"] == "original_text"
    assert by_text["角色主动发言"]["content_kind"] == "character_turn"
    assert by_text["第一层评论"]["reply_to_content_id"] == by_text["正式根帖"]["id"]
    assert by_text["第二层评论"]["reply_to_content_id"] == by_text["第一层评论"]["id"]
    assert not {"仅展示", "仅展示历史", "不能提取的通话总结", "旧候选不可写入", "已删除正文"} & by_text.keys()
    assert sqlite_rows(target / "business.sqlite", "users") == sqlite_rows(sources.business, "users")
    assert {row["uuid"] for row in sqlite_rows(target / "songs.sqlite", "songs")} == {"s1", "s2", "existing-song"}
    existing = stable_nodes(sources.memory)
    assert existing.items() <= stable_nodes(target / "memory.sqlite").items()
    lyrics_id = by_text[OLD_LYRICS]["id"]
    assert sum(row["content_id"] == lyrics_id for row in sqlite_rows(sources.memory, "memory_chunks")) == 1
    assert sum(row["content_id"] == lyrics_id for row in sqlite_rows(target / "memory.sqlite", "memory_chunks")) > 1


@pytest.mark.asyncio
async def test_preflight_preserves_wal_and_refuses_overlapping_target(source_snapshot, tmp_path):
    sources, collection, mapping = source_snapshot
    sources = repair_sources(sources, collection, mapping)
    work = tmp_path / "work"
    with closing(sqlite3.connect(sources.business)) as db:
        db.execute("PRAGMA journal_mode=WAL")
        db.execute("PRAGMA wal_autocheckpoint=0")
        db.execute("UPDATE call_maintenance_batches SET status='frozen'")
        db.commit()
        wal = sources.business.with_name(sources.business.name + "-wal")
        before = [file_hash(path) for path in (sources.business, wal)]
        summary = preflight(sources, CONFIG, work, character_id=ACCESS.character_id)
        assert not summary["can_build"]
        assert {r["code"] for r in json_lines(work / "issues.jsonl")} == {"unfinished_maintenance"}
        assert [file_hash(path) for path in (sources.business, wal)] == before
    with pytest.raises(ValueError, match="输出目录与源路径重叠"):
        await build(
            sources, CONFIG, work, sources.legacy_index, Embeddings(), offline=True, character_id=ACCESS.character_id
        )


def minimal_sources(tmp_path):
    business, songs = tmp_path / "business.sqlite", tmp_path / "song-source.sqlite"
    with closing(sqlite3.connect(business)) as db, db:
        db.execute("CREATE TABLE users(uuid TEXT)")
        db.execute("CREATE TABLE conversations(uuid, user_id, character_id, source, type, content, timestamp)")
    create_songs(songs)
    return MigrationSources(business, songs)


def test_database_alias_uses_resolved_sidecars_for_read_digest_and_isolation(tmp_path):
    sources = minimal_sources(tmp_path)
    path = sources.songs
    alias = path.with_name(path.name + ("." if os.name == "nt" else ".alias"))
    if os.name != "nt":
        alias.symlink_to(path)
    assert alias.samefile(path)
    with closing(sqlite3.connect(path)) as writer:
        writer.execute("PRAGMA journal_mode=WAL")
        writer.execute("PRAGMA user_version=1")
        wal, shm = sqlite_sidecars(alias)
        assert (wal, shm) == sqlite_sidecars(path)
        assert sqlite_info(alias) == sqlite_info(path)
        assert sqlite_info(alias)["wal_sha256"]
        with read_sql(alias) as snapshot:
            assert snapshot.execute("PRAGMA user_version").fetchone()[0] == 1
        output = tmp_path / "output.sqlite-wal"
        os.link(wal, output)
        with pytest.raises(ValueError, match="同一物理文件"):
            ensure_isolated(replace(sources, songs=alias), output)


@pytest.mark.asyncio
@pytest.mark.parametrize("kind", ["songs", "business"])
async def test_same_receipt_resume_rejects_hard_link_to_source(tmp_path, kind):
    sources = minimal_sources(tmp_path)
    with closing(sqlite3.connect(sources.songs)) as db, db:
        db.execute("DELETE FROM songs WHERE uuid='s2'")
        db.execute("PRAGMA user_version=1")
    work, target = tmp_path / "work", tmp_path / "target"
    options = {"offline": True, "character_id": ACCESS.character_id}
    await build(sources, CONFIG, work, target, Embeddings(), **options)
    receipt = (target / "migration.json").read_bytes()
    source = getattr(sources, kind)
    aliased = target / f"{kind}.sqlite"
    aliased.unlink()
    os.link(source, aliased)
    assert aliased.samefile(source)
    before = {path: sqlite_info(path) for path in (sources.business, sources.songs)}
    embedder = Embeddings()
    with pytest.raises(ValueError, match="同一物理文件"):
        await build(sources, CONFIG, work, target, embedder, **options)
    assert embedder.calls == 0 and (target / "migration.json").read_bytes() == receipt
    assert {path: sqlite_info(path) for path in before} == before
    with read_sql(sources.songs) as db:
        assert db.execute("PRAGMA user_version").fetchone()[0] == 1


@pytest.mark.asyncio
@pytest.mark.parametrize("suffix", ["-wal", "-shm"])
async def test_same_receipt_resume_rejects_hard_link_to_source_song_sidecar(tmp_path, suffix):
    sources = minimal_sources(tmp_path)
    work, target = tmp_path / "work", tmp_path / "target"
    options = {"offline": True, "character_id": ACCESS.character_id}
    with closing(sqlite3.connect(sources.songs)) as writer:
        writer.execute("PRAGMA journal_mode=WAL")
        writer.execute("PRAGMA wal_autocheckpoint=0")
        writer.execute("DELETE FROM songs WHERE uuid='s2'")
        writer.execute("PRAGMA user_version=1")
        writer.commit()
        await build(sources, CONFIG, work, target, Embeddings(), **options)
        target_songs = target / "songs.sqlite"
        assert not target_songs.samefile(sources.songs)
        source_sidecar = sources.songs.with_name(sources.songs.name + suffix)
        target_sidecar = target_songs.with_name(target_songs.name + suffix)
        target_sidecar.unlink(missing_ok=True)
        os.link(source_sidecar, target_sidecar)
        before = sqlite_info(sources.songs)
        before_sidecar = file_hash(source_sidecar)
        receipt = (target / "migration.json").read_bytes()
        assert before["wal_sha256"] and target_sidecar.samefile(source_sidecar)
        with pytest.raises(ValueError, match="同一物理文件"):
            await build(sources, CONFIG, work, target, Embeddings(), **options)
        assert sqlite_info(sources.songs) == before
        assert file_hash(source_sidecar) == before_sidecar
        assert (target / "migration.json").read_bytes() == receipt
        assert writer.execute("PRAGMA user_version").fetchone()[0] == 1


@pytest.mark.asyncio
@pytest.mark.parametrize(
    ("field", "value"),
    [
        ("aliases", '["篡改别名"]'),
        ("singers", "篡改旧署名"),
        ("singer_names", '["篡改署名"]'),
        ("uploader", "篡改上传者"),
        ("lyric_keywords", '["篡改关键词"]'),
        ("occurred_at", "2025-01-01T00:00:00+00:00"),
    ],
)
async def test_verify_checks_song_fields_even_when_input_hash_matches(tmp_path, field, value):
    sources = minimal_sources(tmp_path)
    migrate_song_database(sources.songs)
    with closing(sqlite3.connect(sources.songs)) as db, db:
        db.execute("DELETE FROM songs WHERE uuid='s2'")
        db.execute(
            "UPDATE songs SET aliases=?, singer_names=?, lyric_keywords=?, occurred_at=? WHERE uuid='s1'",
            ('["原别名"]', '["洛天依","另一位歌手"]', '["原关键词"]', WHEN),
        )
    work, target = tmp_path / "work", tmp_path / "target"
    options = {"character_id": ACCESS.character_id}
    await build(sources, CONFIG, work, target, Embeddings(), offline=True, **options)
    assert verify(sources, CONFIG, work, target, **options)["unresolved_records"] == 0
    with closing(sqlite3.connect(target / "songs.sqlite")) as db, db:
        original_hash = db.execute("SELECT input_hash FROM songs WHERE uuid='s1'").fetchone()
        assert original_hash[0]
        db.execute(f"UPDATE songs SET {field}=? WHERE uuid='s1'", (value,))
        assert db.execute("SELECT input_hash FROM songs WHERE uuid='s1'").fetchone() == original_hash
    with pytest.raises(ValueError, match=f"歌曲副本和来源计划不一致：{field}"):
        verify(sources, CONFIG, work, target, **options)


@pytest.mark.asyncio
@pytest.mark.parametrize(
    ("version", "extension"),
    [(0, "pure"), (1, "pure"), (1, "partial"), (1, "full"), (2, "full")],
)
async def test_song_source_versions_pass_all_commands_without_rewriting_snapshot(tmp_path, version, extension):
    sources = minimal_sources(tmp_path)
    if extension == "full":
        migrate_song_database(sources.songs)
    mapping = tmp_path / "mapping.json"
    mapping.write_text(
        json.dumps(
            {"songs": {"s1": {"source": "bilibili", "external_song_id": "s1", "evidence": "源存档"}}},
            ensure_ascii=False,
        ),
        encoding="utf-8",
    )
    sources = replace(sources, mapping=mapping)
    work, target = tmp_path / "work", tmp_path / "target"
    options = {"character_id": ACCESS.character_id}
    with closing(sqlite3.connect(sources.songs)) as db:
        db.execute("PRAGMA journal_mode=WAL")
        db.execute("PRAGMA wal_autocheckpoint=0")
        if extension == "partial":
            db.execute("ALTER TABLE songs ADD COLUMN aliases JSON")
        db.execute(f"PRAGMA user_version={version}")
        db.execute("DELETE FROM songs WHERE uuid='s2'")
        db.execute("UPDATE songs SET lyrics='已提交到 WAL 的歌词' WHERE uuid='s1'")
        db.commit()
        before = sqlite_info(sources.songs)
        assert before["wal_sha256"]
        assert preflight(sources, CONFIG, work, **options)["can_build"]
        await build(sources, CONFIG, work, target, Embeddings(), offline=True, **options)
        assert verify(sources, CONFIG, work, target, **options)["unresolved_records"] == 0
        assert sqlite_info(sources.songs) == before
    path = target / "songs.sqlite"
    open_song_database({"db_folder": str(target), "db_file": path.name}).dispose()
    (row,) = sqlite_rows(path, "songs")
    assert (row["uuid"], row["lyrics"], row["index_state"]) == ("s1", "已提交到 WAL 的歌词", "ready")


@pytest.mark.asyncio
@pytest.mark.parametrize("damage", ["PRAGMA user_version=1", "DROP INDEX songs_pending_index"])
async def test_verify_rejects_damaged_target_schema_even_when_songs_are_empty(tmp_path, damage):
    sources = minimal_sources(tmp_path)
    with closing(sqlite3.connect(sources.songs)) as db, db:
        db.execute("DELETE FROM songs")
    work, target = tmp_path / "work", tmp_path / "target"
    assert preflight(sources, CONFIG, work)["can_build"]
    await build(sources, CONFIG, work, target, Embeddings(), offline=True)
    assert verify(sources, CONFIG, work, target)["contents"] == 0
    with closing(sqlite3.connect(target / "songs.sqlite")) as db, db:
        db.execute(damage)
    error = "schema 1 requires schema 2" if damage.startswith("PRAGMA") else "missing index songs_pending_index"
    with pytest.raises(RuntimeError, match=error):
        verify(sources, CONFIG, work, target)
    if damage.startswith("DROP"):
        with pytest.raises(RuntimeError, match=error):
            await build(sources, CONFIG, work, target, Embeddings(), offline=True)


def test_preflight_rejects_invalid_song_source_even_when_empty(tmp_path):
    sources = minimal_sources(tmp_path)
    with closing(sqlite3.connect(sources.songs)) as db, db:
        db.execute("DELETE FROM songs")
        db.execute("ALTER TABLE songs ADD COLUMN aliases VARCHAR")
        db.execute("PRAGMA user_version=1")
    with pytest.raises(RuntimeError, match="songs.aliases must be a stored JSON"):
        preflight(sources, CONFIG, tmp_path / "work")


@pytest.mark.asyncio
@pytest.mark.parametrize(
    ("parent", "root", "error"),
    [
        ("missing", "post", "dangling_reply"),
        ("parent", "other-post", "cross_thread_reply"),
        ("reply", "post", "cyclic_reply"),
    ],
)
async def test_invalid_reply_blocks_preflight(source_snapshot, tmp_path, parent, root, error):
    sources, collection, mapping = source_snapshot
    sources = repair_sources(sources, collection, mapping)
    with closing(sqlite3.connect(sources.business)) as db, db:
        db.execute(
            "INSERT INTO dynamic_posts SELECT 'other-post', author_id, author_type, owner_user_id, "
            "status, memory_policy, created_at, content, visibility FROM dynamic_posts"
        )
        db.execute("UPDATE dynamic_comments SET parent_comment_id=?, dynamic_id=? WHERE id='reply'", (parent, root))
    work = tmp_path / "work"
    assert not preflight(sources, CONFIG, work, character_id=ACCESS.character_id)["can_build"]
    assert error in {r["code"] for r in json_lines(work / "issues.jsonl")}


@pytest.mark.asyncio
async def test_index_failure_and_offline_repair(source_snapshot, tmp_path, monkeypatch):
    sources, collection, mapping = source_snapshot
    sources = repair_sources(sources, collection, mapping)
    target, work = tmp_path / "target", tmp_path / "work"
    options = {"character_id": ACCESS.character_id}
    with pytest.raises(RuntimeError, match="embedding interrupted"):
        await build(sources, CONFIG, work, target, Embeddings(fail_at=2), offline=True, **options)
    memory_path, index_path, song_path = target / "memory.sqlite", target, target / "songs.sqlite"
    with pytest.raises(IndexConfigurationConflict, match="迁移未完成"):
        open_runtime_memory(target, song_path)
    original = stable_nodes(memory_path)
    assert len(original) > 10
    song_engine = open_song_database({"db_folder": str(target), "db_file": song_path.name})
    engine = create_engine(URL.create("sqlite", database=str(memory_path)))
    try:
        store = MemoryStore(
            engine=engine,
            embeddings=Embeddings(),
            vector_index=ChromaMemoryIndex(index_path, CONFIG),
            songs=SongRows(song_engine),
        )
        memory = search_memory(store)
        query = migrated_query()
        with pytest.raises(MemoryIndexNotReadyError):
            await memory.search(ACCESS, query, max_candidates=3)
        await asyncio.to_thread(invoke_rebuild, monkeypatch, memory_path, index_path, song_path)
        assert stable_nodes(memory_path) == original
        with pytest.raises(IndexConfigurationConflict, match="迁移未完成"):
            open_runtime_memory(target, song_path)
        assert verify(sources, CONFIG, work, target, **options)["replies"] == 2
        await asyncio.to_thread(check_restarted_runtime, target)
    finally:
        song_engine.dispose()
        engine.dispose()


def stable_nodes(path):
    return {
        row["id"]: (row["object_id"], row["acceptance_id"], row["reply_to_content_id"], row["content"])
        for row in sqlite_rows(path, "agent_memory_records")
    }


def open_runtime_memory(target, songs):
    options = CONFIG.manifest()
    for key in ("embedding_model", "config_hash"):
        options.pop(key, None)
    aliases = target / "aliases.json"
    aliases.write_text("[]", encoding="utf-8")
    return build_chat_memory(
        {
            "index_directory": str(target),
            "index": options,
            "search": {},
            "max_candidates": 10,
            "public_aliases_file": str(aliases),
            "song_database": {"db_folder": str(target), "db_file": songs.name},
        },
        llm_service=SimpleNamespace(
            register_embedding_module=lambda *_: Embeddings(), register_rerank_module=lambda *_: None
        ),
        database=SimpleNamespace(chat_rounds=object(), dynamic_store=object()),
        character_ids=frozenset({ACCESS.character_id}),
    )


def check_restarted_runtime(target):
    # 新进程通过真实装配读取磁盘，避免复用当前进程的 Chroma 客户端。
    script = """
import asyncio
import sys
from pathlib import Path
from types import ModuleType

project_tests = ModuleType("tests")
project_tests.__path__ = [str(Path.cwd() / "tests")]
sys.modules["tests"] = project_tests
from tests.integration.persistence.test_memory_v1_migration import (
    check_search_recovered, migrated_query, open_runtime_memory,
)
target = Path(sys.argv[1])
memory = open_runtime_memory(target, target / "songs.sqlite")
asyncio.run(check_search_recovered(memory.record_store, memory, migrated_query()))
"""
    result = subprocess.run(
        [sys.executable, "-c", script, str(target)],
        cwd=Path(__file__).resolve().parents[3],
        capture_output=True,
        check=False,
        timeout=45,
    )
    assert result.returncode == 0, (result.stdout, result.stderr)


def search_memory(store):
    return Memory(
        store=store,
        character_ids=frozenset({ACCESS.character_id}),
        search_config=MemorySearchConfig(count_tokens=len),
    )


def migrated_query():
    return MemoryQuery("答辩", NOW, "Asia/Shanghai", ("user",), kinds=("chat_round", "fact"))


def invoke_rebuild(monkeypatch, memory_path, index_path, song_path):
    script = Path(__file__).resolve().parents[3] / "scripts" / "rebuild_memory_v1.py"
    spec = spec_from_file_location("migration_test_rebuild", script)
    rebuild_memory_v1 = module_from_spec(spec)
    spec.loader.exec_module(rebuild_memory_v1)

    class OfflineService:
        def __init__(self, config):
            assert config["available_embeddings"]["rebuild"]["model"] == CONFIG.embedding_model

        def register_embedding_module(self, *args):
            return Embeddings()

    monkeypatch.setattr(rebuild_memory_v1, "LLMService", OfflineService)
    monkeypatch.setenv("MIGRATION_TEST_KEY", "test")
    monkeypatch.setattr(
        sys,
        "argv",
        [
            "rebuild_memory_v1.py",
            "--offline",
            "--database",
            str(memory_path),
            "--song-database",
            str(song_path),
            "--index",
            str(index_path),
            "--manifest",
            str(index_path / "index.json"),
            "--base-url",
            "https://example.test",
            "--key-env",
            "MIGRATION_TEST_KEY",
        ],
    )
    rebuild_memory_v1.main()


async def check_search_recovered(store, memory, query):
    snapshot = await store.snapshot()
    lyrics_id = next(row["id"] for row in snapshot.contents if row["content"] == LYRICS)
    lyrics = sorted((r for r in snapshot.chunks if r["content_id"] == lyrics_id), key=lambda row: row["position"])
    assert [(r["start_offset"], r["end_offset"]) for r in lyrics[:2]] == [(0, 256), (192, 448)]
    vector, keyword = await store.recall("答辩", {r["id"] for r in lyrics}, 5, 5)
    assert vector and keyword
    result = await memory.search(ACCESS, query, max_candidates=3)
    found = {material.content_ref.node_id for item in result.items for material in item.materials}
    user_contents = {row["id"] for row in snapshot.contents if row["id"] in found and "答辩" in row["content"]}
    user_fragments = {row["id"] for row in snapshot.chunks if row["content_id"] in user_contents}
    vector, keyword = await store.recall("答辩", user_fragments, 5, 5)
    assert user_fragments and {hit.chunk_id for hit in vector} == {hit.chunk_id for hit in keyword} == user_fragments


@pytest.mark.asyncio
async def test_dual_chat_tables_merge_image_description_and_timestamp(source_snapshot, tmp_path):
    sources = repair_sources(*source_snapshot)
    image = {**message("image", "蓝色图片的描述"), "type": "image"}
    later = (NOW + timedelta(seconds=1)).isoformat()
    with closing(sqlite3.connect(sources.business)) as db, db:
        db.execute(
            "INSERT INTO conversations (uuid, user_id, character_id, source, type, content, timestamp)"
            " VALUES (:uuid, :user_id, :character_id, :source, :type, :content, :timestamp)",
            image,
        )
        make_table(
            db,
            "chat_history_messages",
            [{**image, "content": ""}, {**message("loose", "无轮次旧记录"), "timestamp": later}],
        )
    work, target = tmp_path / "work", tmp_path / "target"
    await build(sources, CONFIG, work, target, Embeddings(), offline=True, character_id=ACCESS.character_id)
    report = json_lines(work / "dispositions.jsonl")
    for identity, text in (("image", "蓝色图片的描述"), ("loose", "无轮次旧记录")):
        pair = [row for row in report if row["source_id"] == identity]
        assert {row["source_kind"] for row in pair} == {"conversations", "chat_history_messages"}
        assert pair[0]["target"] == pair[1]["target"]
        matched = [
            row for row in sqlite_rows(target / "memory.sqlite", "agent_memory_records") if row["content"] == text
        ]
        assert len(matched) == 1 and matched[0]["occurred_at"] == WHEN


@pytest.fixture
def historical_sources(tmp_path):
    sources = minimal_sources(tmp_path)
    with closing(sqlite3.connect(sources.business)) as db, db:
        db.execute("INSERT INTO users VALUES (?)", (ACCESS.user_id,))
    with closing(sqlite3.connect(sources.songs)) as db, db:
        db.execute("DELETE FROM songs")
    return sources


@pytest.mark.asyncio
async def test_migration_preserves_non_textual_history(historical_sources, tmp_path):
    sources = historical_sources
    audio = {"media_id": "voice", "duration_ms": 1064}
    history = [
        {**message("image-empty", "", meta_data={"media_id": "img"}), "type": "image"},
        {**message("image-placeholder", "[图片]", meta_data={"media_id": "img2"}), "type": "image"},
        {**message("audio-placeholder", "[语音消息]", meta_data=audio), "type": "audio"},
        {**message("audio-with-text", "[语音消息]", meta_data={**audio, "transcript": "有语音转写"}), "type": "audio"},
        message("empty-text", ""),
        {**message("untyped-empty", "  "), "type": None},
    ]
    with closing(sqlite3.connect(sources.business)) as db, db:
        make_table(db, "chat_history_messages", history)
    work, target = tmp_path / "work", tmp_path / "target"
    options = {"character_id": ACCESS.character_id}
    assert preflight(sources, CONFIG, work, **options)["blocking_issues"] == 2
    assert {(r["source_id"], r["code"]) for r in json_lines(work / "issues.jsonl")} == {
        ("empty-text", "missing_text"),
        ("untyped-empty", "missing_text"),
    }
    with closing(sqlite3.connect(sources.business)) as db, db:
        db.execute("DELETE FROM chat_history_messages WHERE uuid IN ('empty-text', 'untyped-empty')")
    assert preflight(sources, CONFIG, work, **options)["can_build"]
    media = [entry for entry in json_lines(work / "dispositions.jsonl") if entry["reason"] == "non_textual_media"]
    assert {r["source_id"] for r in media} == {"image-empty", "image-placeholder", "audio-placeholder"}
    assert all(r["target"] is None and r["source_kind"] == "chat_history_messages" for r in media)
    await build(sources, CONFIG, work, target, Embeddings(), offline=True, **options)
    assert verify(sources, CONFIG, work, target, **options)["unresolved_records"] == 0
    assert sqlite_rows(target / "business.sqlite", "chat_history_messages") == sqlite_rows(
        sources.business, "chat_history_messages"
    )
    assert [r["content"] for r in sqlite_rows(target / "memory.sqlite", "agent_memory_records")] == ["有语音转写"]


@pytest.mark.asyncio
@pytest.mark.parametrize(
    ("content", "transcript"),
    [("[音频]听不清", None), ("[音频]用户说：“明天见”", "明天见")],
)
async def test_migration_of_audio_saved_in_both_chat_tables(historical_sources, tmp_path, content, transcript):
    sources = historical_sources
    media = {"media_id": "voice", "duration_ms": 1064}
    history = {**message("audio", "[语音消息]", meta_data=media), "type": "audio"}
    original = {
        **history,
        "content": content,
        "meta_data": json.dumps({**media, "transcript": transcript, "sound_description": None}),
    }
    with closing(sqlite3.connect(sources.business)) as db, db:
        make_table(db, "chat_history_messages", [history])
        db.execute("ALTER TABLE conversations ADD COLUMN meta_data")
        db.execute(
            "INSERT INTO conversations VALUES (:uuid, :user_id, :character_id, :source, :type, :content,"
            " :timestamp, :meta_data)",
            original,
        )

    work, target = tmp_path / "work", tmp_path / "target"
    options = {"character_id": ACCESS.character_id}
    assert preflight(sources, CONFIG, work, **options)["can_build"]
    receipts = [r for r in json_lines(work / "dispositions.jsonl") if r["source_id"] == "audio"]
    assert {r["source_kind"] for r in receipts} == {"conversations", "chat_history_messages"}
    reason = "independent_original" if transcript else "non_textual_media"
    assert {r["reason"] for r in receipts} == {reason}
    assert receipts[0]["target"] == receipts[1]["target"]
    if transcript is None:
        assert receipts[0]["target"] is None
    await build(sources, CONFIG, work, target, Embeddings(), offline=True, **options)
    assert verify(sources, CONFIG, work, target, **options)["contents"] == int(transcript is not None)
    assert [r["content"] for r in sqlite_rows(target / "memory.sqlite", "agent_memory_records")] == (
        [transcript] if transcript else []
    )
    for table in ("conversations", "chat_history_messages"):
        assert sqlite_rows(target / "business.sqlite", table) == sqlite_rows(sources.business, table)


def write_historical_report(directory):
    directory.mkdir()
    path = directory / "citywalk_20261117_043822.json"
    report = {
        "title": "逛街小洛",
        "created_at": "2026-11-17T04:38:22",
        "overview": {"city": "杭州"},
        "places": ["西湖"],
        "event_cards": [
            {
                "index": 1,
                "time": "10:15",
                "poi": {"name": "西湖"},
                "moving_activity": "步行到湖边",
                "poi_activity": "看到了水鸟",
                "environment_feedback": "湖面有微风",
            },
        ],
        "poi_details": [],
        "diary_text": "今天到西湖看水鸟",
        "dynamic_content": "今天到西湖看水鸟",
        "dynamic_id": "old-dynamic",
    }
    path.write_text(json.dumps(report, ensure_ascii=False), encoding="utf-8")
    return path


@pytest.mark.asyncio
async def test_migration_uses_legacy_citywalk_filename_as_source(historical_sources, tmp_path):
    report = write_historical_report(tmp_path / "reports")
    sources = replace(historical_sources, citywalk=report.parent)
    work, target = tmp_path / "work", tmp_path / "target"
    options = {"character_id": ACCESS.character_id}
    original = file_hash(report)
    assert preflight(sources, CONFIG, work, **options)["can_build"]
    audit = (work / "dispositions.jsonl").read_bytes()
    await build(sources, CONFIG, work, target, Embeddings(), offline=True, **options)
    assert (work / "dispositions.jsonl").read_bytes() == audit
    assert verify(sources, CONFIG, work, target, **options)["contents"] == 2
    (disposition,) = (r for r in json_lines(work / "dispositions.jsonl") if r["source_kind"] == "citywalk_reports")
    assert (disposition["source_kind"], disposition["source_id"], disposition["reason"]) == (
        "citywalk_reports",
        report.stem,
        "migrated_walk",
    )
    (acceptance,) = sqlite_rows(target / "memory.sqlite", "memory_acceptances")
    assert (acceptance["source_namespace"], acceptance["source_record_id"]) == ("citywalk_report", report.stem)
    nodes = sqlite_rows(target / "memory.sqlite", "agent_memory_records")
    assert {r["content_kind"]: r["content"] for r in nodes} == {
        "observation": "西湖\n步行到湖边\n看到了水鸟\n湖面有微风",
        "summary": "今天到西湖看水鸟",
    }
    assert all(json.loads(r["material_map"])[0]["report_id"] == report.stem for r in nodes)
    memory = open_runtime_memory(target, target / "songs.sqlite")
    query = MemoryQuery(
        "西湖",
        NOW,
        "Asia/Shanghai",
        ("character",),
        kinds=("citywalk",),
        date_from=date(2026, 11, 16),
        date_to=date(2026, 11, 16),
    )
    (found,) = await memory.locate_citywalk(ACCESS, query, "西湖")
    assert found.node_id == disposition["target"]["object_id"]
    assert file_hash(report) == original


def add_historical_walk_vectors(sources, tmp_path, records):
    sources = replace(sources, legacy_index=tmp_path / "vector_store")
    client = chromadb.PersistentClient(path=str(sources.legacy_index), settings=Settings(anonymized_telemetry=False))
    collection = client.create_collection(sources.legacy_collection, embedding_function=None)
    meta = {
        "memory_type": "citywalk_memory",
        "source": "citywalk",
        "user_id": "__citywalk__",
        "city": "杭州",
        "citywalk_date": "2026-11-16",
    }
    collection.add(
        ids=[identity for identity, _, _ in records],
        embeddings=[[1.0, 0.0]] * len(records),
        documents=[text for _, text, _ in records],
        metadatas=[{**meta, **extra} for _, _, extra in records],
    )
    return sources, collection


@pytest.mark.asyncio
async def test_migration_deduplicates_or_recovers_only_identified_citywalk_vectors(historical_sources, tmp_path):
    report = write_historical_report(tmp_path / "reports")
    sources, collection = add_historical_walk_vectors(
        replace(historical_sources, citywalk=report.parent),
        tmp_path,
        [
            ("covered", "10:15 西湖    看到了水鸟", {}),
            ("uncovered", "15:30 运河 见到货船经过", {}),
            ("wrong-city", "看到了水鸟", {"city": "苏州"}),
            ("by-activity", "报告省略了这一原文", {"activity_id": report.stem}),
            ("by-report", "旧版摘要表述不同", {"report_id": report.stem, "activity_id": report.stem}),
            ("unknown-type", "旧事实", {"memory_type": "user_fact"}),
            ("unknown-origin", "未知来源", {"source": "other"}),
            ("unknown-user", "其他用户", {"user_id": ACCESS.user_id}),
        ],
    )
    unknown = ["unknown-type", "unknown-origin", "unknown-user"]
    work, target = tmp_path / "work", tmp_path / "target"
    assert not preflight(sources, CONFIG, work)["can_build"]
    assert {r["source_id"] for r in json_lines(work / "issues.jsonl") if r["code"] == "unknown_ownership"} >= {
        "covered",
        "uncovered",
    }
    options = {"character_id": ACCESS.character_id}
    assert preflight(sources, CONFIG, work, **options)["blocking_issues"] == len(unknown)
    assert {(r["source_id"], r["code"]) for r in json_lines(work / "issues.jsonl")} == {
        (identity, "unknown_ownership") for identity in unknown
    }
    collection.delete(ids=unknown)
    assert preflight(sources, CONFIG, work, **options)["can_build"]
    await build(sources, CONFIG, work, target, Embeddings(), offline=True, **options)
    assert verify(sources, CONFIG, work, target, **options)["contents"] == 4
    disposition = {r["source_id"]: r for r in json_lines(work / "dispositions.jsonl")}
    for identity in ("covered", "by-activity", "by-report"):
        assert disposition[identity]["reason"] == "covered_by_citywalk_report"
        assert disposition[identity]["target"] == disposition[report.stem]["target"]
    assert disposition["wrong-city"]["reason"] == "summary_only_details_unavailable"
    recovered = disposition["uncovered"]
    assert recovered["reason"] == "summary_only_details_unavailable"
    assert recovered["owner_character_id"] == ACCESS.character_id and recovered["subject_user_id"] is None
    nodes = {r["content"]: r for r in sqlite_rows(target / "memory.sqlite", "agent_memory_records")}
    assert "10:15 西湖    看到了水鸟" not in nodes
    node = nodes["15:30 运河 见到货船经过"]
    assert node["id"] == recovered["target"]["content_ids"][0]
    assert node["content_kind"] == "summary" and node["visibility"] == "character_private"
    assert node["owner_character_id"] == ACCESS.character_id and node["subject_user_id"] is None


@pytest.mark.asyncio
async def test_citywalk_vector_keeps_its_metadata_character(historical_sources, tmp_path):
    report = write_historical_report(tmp_path / "reports")
    owner = "other-character"
    sources, _ = add_historical_walk_vectors(
        replace(historical_sources, citywalk=report.parent),
        tmp_path,
        [("other-walk", "今天到西湖看水鸟", {"character_id": owner, "report_id": report.stem})],
    )
    work, target = tmp_path / "work", tmp_path / "target"
    options = {"character_id": ACCESS.character_id}
    assert preflight(sources, CONFIG, work, **options)["can_build"]
    dispositions = {r["source_id"]: r for r in json_lines(work / "dispositions.jsonl")}
    saved = dispositions["other-walk"]
    assert saved["owner_character_id"] == owner and saved["reason"] == "summary_only_details_unavailable"
    assert saved["target"] != dispositions[report.stem]["target"]
    await build(sources, CONFIG, work, target, Embeddings(), offline=True, **options)
    assert verify(sources, CONFIG, work, target, **options)["contents"] == 3
    (node,) = (
        r
        for r in sqlite_rows(target / "memory.sqlite", "agent_memory_records")
        if r["id"] in saved["target"]["content_ids"]
    )
    assert (node["owner_character_id"], node["visibility"]) == (owner, "character_private")


@pytest.mark.asyncio
async def test_conflicting_citywalk_vector_evidence_blocks_migration(historical_sources, tmp_path):
    report = write_historical_report(tmp_path / "reports")
    mapping = tmp_path / "mapping.json"
    mapping.write_text(
        json.dumps(
            {
                "legacy_character_memory_ids": {
                    "mapped-conflict": {"character_id": ACCESS.character_id, "evidence": "已核对历史记录"}
                }
            }
        ),
        encoding="utf-8",
    )
    with closing(sqlite3.connect(historical_sources.business)) as db, db:
        make_table(
            db,
            "citywalk_reports",
            [dict(report_id="report-b", event_id="event-b", summary="另一场报告", created_at=WHEN)],
        )
    sources, _ = add_historical_walk_vectors(
        replace(historical_sources, citywalk=report.parent, mapping=mapping),
        tmp_path,
        [
            ("mapped-conflict", "人工证据与已有归属不同", {"owner_character_id": "other-character"}),
            (
                "fields-conflict",
                "已有归属字段冲突",
                {"owner_character_id": "other-character", "character_id": ACCESS.character_id},
            ),
            ("references-conflict", "指向两个报告", {"report_id": report.stem, "activity_id": "event-b"}),
            ("legacy-references-conflict", "指向两个报告", {"report_id": report.stem, "event_id": "event-b"}),
        ],
    )
    work, target = tmp_path / "work", tmp_path / "target"
    options = {"character_id": ACCESS.character_id}
    assert not preflight(sources, CONFIG, work, **options)["can_build"]
    assert {(r["source_id"], r["code"]) for r in json_lines(work / "issues.jsonl")} == {
        ("mapped-conflict", "unknown_ownership"),
        ("fields-conflict", "unknown_ownership"),
        ("references-conflict", "target_conflict"),
        ("legacy-references-conflict", "target_conflict"),
    }
    with pytest.raises(ValueError, match="issues.jsonl"):
        await build(sources, CONFIG, work, target, Embeddings(), offline=True, **options)
    assert not target.exists()


@pytest.mark.asyncio
async def test_mappable_legacy_reply_preserves_direct_dynamic_parent(source_snapshot, tmp_path):
    sources = repair_sources(*source_snapshot)
    work, target = tmp_path / "work", tmp_path / "target"
    options = {"character_id": ACCESS.character_id}
    assert preflight(sources, CONFIG, work, **options)["can_build"]
    disposals = json_lines(work / "dispositions.jsonl")
    endpoints = {
        row["source_id"]: row["target"]["content_ids"][0]
        for row in disposals
        if row["source_kind"] in {"dynamic_posts", "dynamic_comments"} and row["source_id"] in {"reply", "parent"}
    }
    with closing(sqlite3.connect(sources.business)) as db, db:
        db.execute(
            "INSERT INTO memory_edges (id, relation_type, from_memory_id, to_memory_id) VALUES (?, ?, ?, ?)",
            ("legacy-reply", "reply_to", endpoints["reply"], endpoints["parent"]),
        )
    await build(sources, CONFIG, work, target, Embeddings(), offline=True, **options)
    receipt = next(row for row in json_lines(work / "dispositions.jsonl") if row["source_id"] == "legacy-reply")
    assert receipt["reason"] == "linked_reply" and receipt["related"]["parent_id"] == endpoints["parent"]
    assert stable_nodes(target / "memory.sqlite")[endpoints["reply"]][2] == endpoints["parent"]


@pytest.mark.asyncio
@pytest.mark.parametrize("entry", [{}, {"source": "bilibili", "external_song_id": "s1"}])
async def test_same_name_song_requires_valid_evidence(source_snapshot, tmp_path, entry):
    sources = repair_sources(*source_snapshot)
    evidence = json.loads(sources.mapping.read_text(encoding="utf-8"))
    evidence["songs"]["s1"] = entry
    sources.mapping.write_text(json.dumps(evidence), encoding="utf-8")
    work = tmp_path / "work"
    assert not preflight(sources, CONFIG, work, character_id=ACCESS.character_id)["can_build"]
    issues = json_lines(work / "issues.jsonl")
    assert {"invalid_song_evidence", "ambiguous_song"} <= {row["code"] for row in issues}
    evidence["songs"]["s1"] = {"source": "bilibili", "external_song_id": "s1", "evidence": "已核对采集档案"}
    sources.mapping.write_text(json.dumps(evidence), encoding="utf-8")
    assert preflight(sources, CONFIG, work, character_id=ACCESS.character_id)["can_build"]


@pytest.mark.asyncio
async def test_wrong_business_database_is_distinct_from_valid_empty_tables(source_snapshot, tmp_path):
    sources, _, _ = source_snapshot
    empty = tmp_path / "empty-business.sqlite"
    with closing(sqlite3.connect(empty)) as db, db:
        db.execute("CREATE TABLE users (uuid TEXT)")
        db.execute("CREATE TABLE conversations (uuid, user_id, character_id, source, type, content, timestamp)")
    work = tmp_path / "work"
    clean = MigrationSources(empty, sources.songs)
    assert preflight(clean, CONFIG, work, character_id=ACCESS.character_id)["sources"]["users"] == 0
    with pytest.raises(ValueError, match=r"--database.*users"):
        preflight(replace(clean, business=sources.songs), CONFIG, work)


@pytest.mark.asyncio
async def test_preflight_reports_canonical_material_fk_and_reply_failures(source_snapshot, tmp_path):
    sources = repair_sources(*source_snapshot)
    with closing(sqlite3.connect(sources.memory)) as db, db:
        (bad_fk, materials), (bad_reply, _) = [
            (identity, json.loads(materials))
            for identity, materials in db.execute(
                "SELECT id, material_map FROM agent_memory_records WHERE content_kind LIKE '%turn'"
            )
        ]
        del materials[0]["source_namespace"]
        db.execute(
            "UPDATE agent_memory_records SET acceptance_id='missing-acceptance', material_map=? WHERE id=?",
            (json.dumps(materials), bad_fk),
        )
        db.execute(
            "UPDATE agent_memory_records SET content_kind='comment', reply_to_content_id='absent' WHERE id=?",
            (bad_reply,),
        )
    work = tmp_path / "work"
    assert not preflight(sources, CONFIG, work, character_id=ACCESS.character_id)["can_build"]
    issues = {
        (row["source_id"], row["code"]): row
        for row in json_lines(work / "issues.jsonl")
        if row["severity"] == "blocking"
    }
    assert {(bad_fk, "target_conflict"), (bad_reply, "dangling_reply")} <= issues.keys()
    assert issues[bad_fk, "invalid_source"]["related"]["missing_fields"] == ["source_namespace"]
