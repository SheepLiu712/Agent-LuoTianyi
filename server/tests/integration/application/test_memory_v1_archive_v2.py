"""从本人 HTTP 入口验证两实例恢复与真实双路索引。"""

import asyncio
import io
import json
import sqlite3
from contextlib import closing
from dataclasses import replace
from hashlib import sha256
from pathlib import Path
from zipfile import ZipFile

import httpx
import pytest
from sqlalchemy import create_engine
from sqlalchemy.orm import sessionmaker

from src.agent.memory import Memory, MemorySearchConfig
from src.agent.memory.contracts import MemoryAccess
from src.application.memory_migration import MigrationSources
from src.application.memory_migration import build as migrate
from src.application.user.data_transfer import TransferWorkspace
from src.domain.agent import MediaRef
from src.infrastructure.config.public_aliases import load_public_aliases
from src.infrastructure.data_transfer import decode_import, encode_archive
from src.infrastructure.media.media_resolver import MediaResolutionError, MediaResolutionErrorCode
from src.infrastructure.models.embedding.interface import EmbeddingAPIFactory
from src.infrastructure.models.rerank import RerankHit, RerankModule
from src.infrastructure.persistence.chat_rounds import ChatRoundStore
from src.infrastructure.persistence.database.redis_buffer import RedisBuffer
from src.infrastructure.persistence.database.services.dynamic_store import DynamicStore
from src.infrastructure.persistence.database.services.user_store import UserStore
from src.infrastructure.persistence.database.sql_database import (
    AgentMemoryRecord,
    Base,
    ChatRound,
    CognitiveMaintenanceBatch,
    Conversation,
    ConversationContext,
    DynamicComment,
    DynamicPost,
    MemoryEdgeRecord,
    User,
)
from src.infrastructure.persistence.memory.chroma_index import ChromaMemoryIndex
from src.infrastructure.persistence.memory.chunking import SONG_WINDOWS
from src.infrastructure.persistence.memory.store import MemoryStore
from src.infrastructure.persistence.user_data_transfer import UserDataRepository
from tests.integration.application.test_user_data_transfer import commit as request_commit
from tests.integration.application.test_user_data_transfer import preview, seed_native, transfer  # noqa: F401
from tests.integration.persistence.test_memory_v1_migration import create_songs
from tests.integration.persistence.test_memory_v1_search import fact, query, texts
from tests.integration.persistence.test_memory_v1_select import BUDGET, CONTEXT
from tests.integration.persistence.test_memory_v1_write import (
    CONFIG,
    NOW,
    Embeddings,
    build,
    dynamic_input,
    initialize_index,
    initialize_schema,
    round_input,
)


class OrderRanker:
    async def rerank(self, _query, documents):
        return tuple(RerankHit(index, 1 / (index + 1)) for index in range(len(documents)))


def make_memory(path, sessions, *, alias=None, embedder=None):
    path.mkdir()
    engine = create_engine(f"sqlite:///{path / 'memory.sqlite'}")
    initialize_schema(engine)
    embedder = embedder if embedder is not None else Embeddings()
    config = replace(CONFIG, embedding_model=embedder.model)
    initialize_index(path / "index", config)
    aliases = ()
    if alias:
        alias_file = path / "public_term_aliases.json"
        alias_file.write_text(
            json.dumps([{"alias": "教主", "canonical_name": alias, "description": ""}], ensure_ascii=False),
            encoding="utf-8",
        )
        aliases = load_public_aliases(str(alias_file))
    return (
        Memory(
            store=build(engine, embedder, config)._store,
            character_ids=frozenset({"luotianyi", "other-character"}),
            search_config=MemorySearchConfig(count_tokens=len),
            reranker=RerankModule("Archive", OrderRanker()),
            dynamic_permissions=dynamic_store(sessions),
            public_aliases=aliases,
        ),
        embedder,
        engine,
    )


def dynamic_store(sessions):
    redis = RedisBuffer()
    return DynamicStore({}, sessions, redis, UserStore({}, sessions, redis))


def download(state, user, scope="all"):
    response = state.client.get(f"/user/data/export?scope={scope}", headers=state.headers(user))
    assert response.status_code == 200, response.text
    return response.content


def commit(state, view, **options):
    response = request_commit(state, view, **options)
    assert response.status_code == 200, response.text
    return response.json()


def write(memory, user, item):
    return asyncio.run(memory.write(MemoryAccess("luotianyi", user), item))


def search(memory, user, text, **filters):
    return asyncio.run(memory.search(MemoryAccess("luotianyi", user), query(text, **filters), max_candidates=20))


def build_legacy_archive(state):
    with state.sessions() as db:
        db.add_all(
            [
                Conversation(
                    uuid=key,
                    user_id="alice",
                    character_id="luotianyi",
                    source="user",
                    type="text",
                    content=text,
                    timestamp=NOW.replace(tzinfo=None),
                    index=index,
                    meta_data=json.dumps(flags),
                )
                for index, (key, text, flags) in enumerate(
                    [
                        ("legacy-original", "槐树原文", {}),
                        ("foreign-history", "外部回忆", {"_transfer_external": True, "_transfer_history_only": True}),
                    ],
                    1,
                )
            ]
        )
        db.add(
            ConversationContext(
                user_id="alice",
                character_id="luotianyi",
                context_summary="保存的概要",
                context_memory_count=1,
                maintenance_entry_id="legacy-original",
            )
        )
        db.add(
            CognitiveMaintenanceBatch(
                maintenance_id="legacy-maintenance",
                user_id="alice",
                character_id="luotianyi",
                previous_progress_key="<origin>",
                previous_entry_id=None,
                target_entry_id="legacy-original",
                covered_entry_ids='["legacy-original"]',
                maintained_entry_ids='["legacy-original"]',
                candidates="[]",
                proposed_profile=None,
                input_digest="a" * 64,
                compaction_covered_entry_ids="[]",
            )
        )
        db.commit()
    return download(state, "alice")


def tamper_archive(data, change):
    with ZipFile(io.BytesIO(data)) as original:
        entries = {name: original.read(name) for name in original.namelist()}
    body = json.loads(entries["data.json"])
    change(body)
    entries["data.json"] = json.dumps(body, ensure_ascii=False).encode()
    manifest = json.loads(entries["manifest.json"])
    manifest["files"]["data.json"] = sha256(entries["data.json"]).hexdigest()
    entries["manifest.json"] = json.dumps(manifest).encode()
    result = io.BytesIO()
    with ZipFile(result, "w") as archive:
        for name, value in entries.items():
            archive.writestr(name, value)
    return result.getvalue()


def seed_private_thread(memory):
    dynamics = memory._dynamic_permissions
    ok, _, post = dynamics.create_dynamic(
        author_type="user",
        author_id="alice",
        owner_user_id="alice",
        visibility="private",
        content="院子里的玉兰",
    )
    assert ok
    post_id = post["id"]
    root = replace(
        dynamic_input(post_id, post["content"], user="alice"), subject_user_id="alice", visibility="user_private"
    )
    write(memory, "alice", root)
    return post_id, add_comment(dynamics, memory, "alice", post_id, "直接评论")


def add_comment(dynamics, memory, user, post_id, text, parent=None):
    ok, _, comment = dynamics.create_dynamic_comment(
        dynamic_id=post_id,
        owner_user_id=user,
        author_type="user",
        author_id=user,
        parent_comment_id=parent,
        content=text,
    )
    assert ok
    identity = comment["id"]
    write(memory, user, dynamic_input(identity, text, post=post_id, user=user, parent=parent))
    return identity


def seed_round(state, memory=None, *, status="completed"):
    source = round_input()
    materials = [replace(item, speaker_id="alice") if item.speaker == "user" else item for item in source.materials]
    rows = [
        {
            "message_id": item.source_ref.record_id,
            "speaker": item.speaker,
            "speaker_id": item.speaker_id,
            "text": item.text,
            "occurred_at": NOW.isoformat(),
        }
        for item in materials
    ]
    with state.sessions() as db:
        db.add(
            Conversation(
                uuid="u1",
                user_id="alice",
                character_id="luotianyi",
                type="text",
                source="user",
                content=materials[0].text,
                timestamp=NOW.replace(tzinfo=None),
                meta_data="{}",
                index=3,
            )
        )
        db.add(
            ChatRound(
                round_id="r1",
                user_id="alice",
                character_id="luotianyi",
                kind="chat_round",
                status=status,
                memory_write_state="pending",
                occurred_at=NOW.isoformat(),
                materials_json=json.dumps(rows),
            )
        )
        db.commit()
    if memory is not None:
        write(memory, "alice", replace(source, subject_user_id="alice", materials=tuple(materials)))


def select(memory, user, candidates):
    return asyncio.run(memory.select(MemoryAccess("luotianyi", user), (candidates,), CONTEXT, BUDGET))


def test_native_v2_cross_instance_round_dynamic_and_v1_conversion(transfer, tmp_path):
    target, _, target_engine = make_memory(tmp_path / "target", transfer.sessions, alias="ilem")
    legacy = build_legacy_archive(transfer)
    transfer.service._memory_store = target._store
    restore = preview(transfer, legacy, user="alice")
    assert restore["counts"]["memories"] == 1
    assert commit(transfer, restore, user="alice")["success"]
    source, _, source_engine = make_memory(tmp_path / "source", transfer.sessions, alias="源实例称谓")
    transfer.service._memory_store = source._store
    assert commit(transfer, preview(transfer, legacy, user="alice"), user="alice")["success"]
    seed_round(transfer, source)
    post, parent = seed_private_thread(source)
    add_comment(source._dynamic_permissions, source, "alice", post, "南京博物院", parent)
    data = download(transfer, "alice")
    payload, _ = decode_import(data)
    assert payload["version"] == 2
    assert "public_term_aliases" not in payload
    assert all("index_state" not in row and "chunks" not in row for row in payload["memories"])
    assert "外部回忆" not in {row["content"] for row in payload["memories"]}
    target_business = create_engine(f"sqlite:///{tmp_path / 'target-business.sqlite'}")
    Base.metadata.create_all(target_business)
    target_sessions = sessionmaker(target_business)
    with target_sessions.begin() as db:
        db.add(User(uuid="bob", username="bob", password="hash", auth_token="auth"))
    transfer.service._repository = UserDataRepository(target_sessions)
    transfer.service._memory_store = target._store
    target._dynamic_permissions = dynamic_store(target_sessions)
    view = preview(transfer, data)
    assert commit(transfer, view)["success"]
    assert {"周五答辩", "好", "槐树原文"} <= set(texts(search(target, "bob", "答辩")))
    assert texts(search(target, "bob", "槐树", kinds=("text_record",))) == ["槐树原文"]
    verify_restored_business(target_sessions)
    verify_restored_dynamic(target, target_sessions)
    for engine in (source_engine, target_engine, target_business):
        engine.dispose()


def verify_restored_business(sessions):
    with sessions() as db:
        row = db.query(ChatRound).one()
        items = json.loads(row.materials_json)
        assert row.user_id == "bob" and row.memory_write_state == "written"
        assert items[0]["message_id"] == db.query(Conversation).filter_by(content="周五答辩").one().uuid
        assert items[0]["speaker_id"] == "bob"
        legacy = db.query(Conversation).filter_by(content="外部回忆").one()
        assert json.loads(legacy.meta_data)["_transfer_history_only"] is True
        assert json.loads(legacy.meta_data)["_transfer_external"] is True
        assert db.get(User, "bob").description == "用户喜欢薄荷"
        context = db.query(ConversationContext).one()
        assert db.get(Conversation, context.maintenance_entry_id).content == "槐树原文"


def verify_restored_dynamic(target, sessions):
    candidates = search(target, "bob", "南京博物院", kinds=("dynamic_thread",))
    assert set(texts(candidates)) == {"南京博物院", "院子里的玉兰", "直接评论"}
    with sessions.begin() as db:
        reply = db.query(DynamicComment).filter_by(content="南京博物院").one()
        assert db.get(DynamicComment, reply.parent_comment_id).content == "直接评论"
        post = db.query(DynamicPost).one()
        post_id = post.id
        reply_id = reply.id
    add_comment(target._dynamic_permissions, target, "bob", post_id, "新增评论", reply_id)
    assert "新增评论" not in texts(select(target, "bob", candidates))
    assert "新增评论" in texts(search(target, "bob", "新增评论", kinds=("dynamic_thread",)))
    with sessions.begin() as db:
        db.query(DynamicComment).filter_by(content="南京博物院").one().status = "deleted"
    assert "南京博物院" not in texts(select(target, "bob", candidates))


def test_committed_index_failure_retry_after_preview_cleanup(transfer, tmp_path, monkeypatch):
    memory, embedder, engine = make_memory(tmp_path / "memory", transfer.sessions)
    transfer.service._memory_store = memory._store
    write(memory, "alice", fact("source", "源内容", user="alice"))
    write(memory, "bob", fact("old", "旧目标内容", user="bob"))
    view = preview(transfer, download(transfer, "alice", "memory"))
    embedder.failure = RuntimeError("archive embedding outage")
    failed = commit(transfer, view, mode="replace", confirm_replace=True)
    assert (failed["success"], failed["committed"], failed["failed_phase"]) == (False, True, "index")
    assert failed["backup_id"]
    backup = transfer.client.get(f"/user/data/backups/{failed['backup_id']}", headers=transfer.headers("bob"))
    assert backup.status_code == 200
    assert [row["content"] for row in decode_import(backup.content)[0]["memories"]] == ["旧目标内容"]
    assert transfer.client.get("/user/data/export", headers=transfer.headers("bob")).status_code == 409
    blocked = transfer.client.post(
        "/user/data/import/preview", content=b"new upload", headers=transfer.headers("bob")
    ).json()["detail"]
    assert blocked["preview_id"] == view["preview_id"] and blocked["backup_id"] == failed["backup_id"]
    assert blocked["scope"] == "memory" and blocked["failed_phase"] == "index"
    assert commit(transfer, view, status_only=True) == failed
    expire_preview(transfer, view)
    embedder.failure = None
    transfer.service._memory_store = build(engine, embedder)._store
    write(memory, "bob", fact("old", "替换后新写入的内容", user="bob"))
    monkeypatch.setattr(transfer.repository, "apply", lambda *_a, **_kw: pytest.fail("主库重复替换"))
    result = commit(transfer, view)
    assert result["success"] and result["backup_id"] == failed["backup_id"]
    assert set(texts(search(memory, "bob", "源内容"))) == {"源内容", "替换后新写入的内容"}
    assert texts(search(memory, "alice", "源内容")) == ["源内容"]
    engine.dispose()


def expire_preview(state, view):
    root = state.service._workspace.root
    directory = root / "previews" / view["preview_id"]
    info_path = directory / "info.json"
    info = json.loads(info_path.read_text(encoding="utf-8"))
    info["created_at"] = 0
    info_path.write_text(json.dumps(info), encoding="utf-8")
    state.service._workspace = TransferWorkspace(root)
    state.service._workspace.cleanup_expired()
    assert not directory.exists()


def test_administrator_aliases_are_target_local_and_cannot_be_uploaded(transfer, tmp_path):
    source, original_embedder, source_engine = make_memory(tmp_path / "alias-source", transfer.sessions, alias="源词")
    transfer.service._memory_store = source._store
    write(source, "alice", fact("public-source", "源词", visibility="public", user=None))
    data = download(transfer, "alice")
    assert not decode_import(data)[0]["memories"]
    assert texts(search(source, "alice", "教主")) == ["源词"]
    assert original_embedder.calls[-1] == ["教主\n源词"]
    memory, embedder, engine = make_memory(tmp_path / "aliases", transfer.sessions, alias="ilem")
    transfer.service._memory_store = memory._store
    write(memory, "alice", fact("public-ilem", "ilem", visibility="public", user=None))
    aliases = tmp_path / "aliases" / "public_term_aliases.json"
    original = aliases.read_bytes()
    assert commit(transfer, preview(transfer, data))["success"]
    tampered = transfer.client.post(
        "/user/data/import/preview?scope=chat",
        content=tamper_archive(data, lambda body: body.update(public_term_aliases=[{"alias": "教主"}])),
        headers=transfer.headers("bob"),
    )
    assert tampered.status_code == 400
    assert "public aliases" in tampered.text
    assert texts(search(memory, "alice", "教主")) == texts(search(memory, "bob", "教主")) == ["ilem"]
    assert embedder.calls[-2:] == [["教主\nilem"], ["教主\nilem"]]
    assert aliases.read_bytes() == original
    source_engine.dispose()
    engine.dispose()


def test_archive_after_offline_migration_preserves_fact_source_and_maintenance(transfer, tmp_path):
    build_legacy_archive(transfer)
    with transfer.sessions.begin() as db:
        db.add(
            AgentMemoryRecord(
                id="accepted-fact",
                owner_character_id="luotianyi",
                subject_user_id="alice",
                visibility="private",
                memory_type="user_fact",
                source="chat",
                content="喜欢收集书签",
                meta_data='{"source_ref":{"namespace":"chat_message","record_id":"legacy-original"},"candidate_index":0}',
                created_at=NOW.replace(tzinfo=None),
            )
        )
    song_source = tmp_path / "song-source.sqlite"
    create_songs(song_source)
    with closing(sqlite3.connect(song_source)) as db, db:
        db.execute("DELETE FROM songs WHERE uuid='s2'")
    config = replace(CONFIG, chunker_version=SONG_WINDOWS)
    business = Path(transfer.sessions.kw["bind"].url.database)
    paths = tmp_path / "stage-a"
    asyncio.run(
        migrate(
            MigrationSources(business, song_source),
            config,
            tmp_path / "report",
            paths,
            Embeddings(),
            character_id="luotianyi",
            offline=True,
        )
    )
    migrated_engine = create_engine(f"sqlite:///{paths / 'memory.sqlite'}")
    migrated_business = create_engine(f"sqlite:///{paths / 'business.sqlite'}")
    transfer.service._repository = UserDataRepository(sessionmaker(migrated_business))
    transfer.service._memory_store = MemoryStore(
        engine=migrated_engine, embeddings=Embeddings(), vector_index=ChromaMemoryIndex(paths, config)
    )
    data = download(transfer, "alice")
    target, _, target_engine = make_memory(tmp_path / "restore", transfer.sessions)
    transfer.service._repository = transfer.repository
    transfer.service._memory_store = target._store
    result = commit(transfer, preview(transfer, data))
    assert result["success"] and result["imported"]["memories"] == 2
    assert set(texts(search(target, "bob", "书签"))) == {"喜欢收集书签", "槐树原文"}
    restored = decode_import(download(transfer, "bob"))[0]
    original_id = next(row["uuid"] for row in restored["conversations"] if row["content"] == "槐树原文")
    assert {row["material_map"][0]["source_record_id"] for row in restored["memories"]} == {original_id}
    assert restored["profile"]["description"] == "用户喜欢薄荷"
    batch = restored["chat_maintenance"][0]
    assert batch["target_entry_id"] == original_id and batch["proposed_profile"] is None
    duplicate = commit(transfer, preview(transfer, data))
    assert duplicate["imported"]["memories"] == 0 and duplicate["skipped"]["memories"] == 2
    for engine in (migrated_engine, migrated_business, target_engine):
        engine.dispose()


def test_chat_only_restores_media_and_rounds_without_memory_write(transfer, tmp_path):
    memory, _, engine = make_memory(tmp_path / "chat-scope", transfer.sessions)
    transfer.service._memory_store = memory._store
    seed_native(transfer)
    seed_round(transfer, memory)
    write(memory, "bob", fact("existing", "原有目标记忆", user="bob"))
    result = commit(
        transfer, preview(transfer, download(transfer, "alice", "chat")), mode="replace", confirm_replace=True
    )
    assert result["success"]
    assert not ChatRoundStore(transfer.sessions).recover_pending_writes(character_id="luotianyi", user_id="bob")
    assert texts(search(memory, "bob", "目标")) == ["原有目标记忆"]
    payload, files = decode_import(download(transfer, "bob", "chat"))
    assert len(files) == len(payload["media"]) == len(payload["chat_rounds"]) == 1
    assert payload["chat_rounds"][0]["memory_write_state"] == "written"
    engine.dispose()


@pytest.mark.parametrize(
    ("status", "scope", "expected"),
    [("completed", "all", "pending"), ("interrupted", "all", "pending"), ("completed", "chat", "written")],
)
def test_restore_finished_round_without_memory_respects_selected_scope(transfer, tmp_path, status, scope, expected):
    memory, _, engine = make_memory(tmp_path / "pending-round", transfer.sessions)
    transfer.service._memory_store = memory.record_store
    seed_round(transfer, status=status)
    data = download(transfer, "alice")
    assert commit(transfer, preview(transfer, data, scope=scope))["success"]
    snapshot, _ = decode_import(download(transfer, "bob"))
    assert not snapshot["memories"]
    assert snapshot["chat_rounds"][0]["status"] == status
    assert snapshot["chat_rounds"][0]["memory_write_state"] == expected
    pending = ChatRoundStore(transfer.sessions).recover_pending_writes(character_id="luotianyi", user_id="bob")
    assert bool(pending) == (scope == "all")
    if pending:
        assert pending[0].materials[0].speaker_id == "bob"
        assert pending[0].materials[0].text == "周五答辩"
    engine.dispose()


def test_chat_merge_preserves_same_account_pending_round(transfer, tmp_path):
    memory, _, engine = make_memory(tmp_path / "same-account-round", transfer.sessions)
    transfer.service._memory_store = memory.record_store
    seed_round(transfer)
    data = download(transfer, "alice", "chat")
    rounds = ChatRoundStore(transfer.sessions)
    pending = rounds.recover_pending_writes(character_id="luotianyi", user_id="alice")
    assert len(pending) == 1 and pending[0].round_id == "r1"

    view = preview(transfer, data, user="alice")
    assert commit(transfer, view, user="alice", mode="merge")["success"]
    assert rounds.recover_pending_writes(character_id="luotianyi", user_id="alice") == pending
    engine.dispose()


@pytest.mark.parametrize("relation", ["contains", "reply_to"])
def test_v1_unmappable_edge_reports_reason_before_commit(transfer, tmp_path, relation):
    memory, _, engine = make_memory(tmp_path / "edge-target", transfer.sessions)
    with transfer.sessions.begin() as db:
        for identity in ("first", "second"):
            db.add(
                AgentMemoryRecord(
                    id=identity,
                    subject_user_id="alice",
                    owner_character_id="luotianyi",
                    visibility="private",
                    memory_type="user_fact",
                    source="chat",
                    content=identity,
                    created_at=NOW.replace(tzinfo=None),
                )
            )
        db.flush()
        db.add(
            MemoryEdgeRecord(id="legacy-edge", from_memory_id="first", to_memory_id="second", relation_type=relation)
        )
    data = download(transfer, "alice", "memory")
    assert decode_import(data)[0]["memory_edges"][0]["relation_type"] == relation
    transfer.service._memory_store = memory.record_store
    response = transfer.client.post("/user/data/import/preview", headers=transfer.headers("bob"), content=data)
    assert response.status_code == 400
    reason = "unknown_edge" if relation == "contains" else "cross_thread_reply"
    detail = response.json()["detail"]["code"]
    assert "legacy-edge" in detail and reason in detail
    if relation == "contains":
        assert relation in detail
    engine.dispose()


@pytest.mark.parametrize("field", ["meta_data", "preferences"])
def test_preview_rejects_protected_alias_in_serialized_field(transfer, tmp_path, field):
    memory, _, engine = make_memory(tmp_path / "nested-alias", transfer.sessions)
    seed_round(transfer, memory)
    transfer.service._memory_store = memory.record_store
    encoded = json.dumps({"nested": [{"public_aliases": [{"alias": "越权别名"}]}]}, ensure_ascii=False)

    def inject(payload):
        row = payload["conversations"][0] if field == "meta_data" else payload["profile"]
        row[field] = encoded

    data = tamper_archive(download(transfer, "alice"), inject)
    response = transfer.client.post("/user/data/import/preview", content=data, headers=transfer.headers("bob"))
    assert response.status_code == 400
    assert "public aliases" in response.json()["detail"]["code"]
    engine.dispose()


def test_private_dynamic_image_round_trip_for_memory_scope_and_account_isolation(transfer, tmp_path):
    memory, _, engine = make_memory(tmp_path / "private-image", transfer.sessions)
    transfer.service._memory_store = memory.record_store
    original = seed_native(transfer)
    ok, _, post = memory._dynamic_permissions.create_dynamic(
        author_type="user",
        author_id="alice",
        owner_user_id="alice",
        visibility="private",
        content="带图私有动态",
        image_refs=[original],
    )
    assert ok
    expected = transfer.resolver.resolve(MediaRef(media_id=original), owner_user_id="alice", expected_kind="image").data
    full = download(transfer, "alice")
    data, files = decode_import(full, scope="memory")
    assert json.loads(data["dynamic_posts"][0]["image_refs"]) == [original] and len(files) == 1
    assert not decode_import(download(transfer, "bob", "memory"))[0]["media"]
    view = preview(transfer, full, scope="memory")
    result = commit(transfer, view)
    assert result["success"], result
    payload, files = decode_import(download(transfer, "bob", "memory"))
    restored = payload["dynamic_posts"][0]
    (copied,) = json.loads(restored["image_refs"])
    assert restored["id"] != post["id"] and restored["author_id"] == restored["owner_user_id"] == "bob"
    assert copied != original and len(files) == 1
    assert (
        transfer.resolver.resolve(MediaRef(media_id=copied), owner_user_id="bob", expected_kind="image").data
        == expected
    )
    for user, media_id in (("alice", copied), ("bob", original)):
        with pytest.raises(MediaResolutionError) as error:
            transfer.resolver.resolve(MediaRef(media_id=media_id), owner_user_id=user, expected_kind="image")
        assert error.value.code == MediaResolutionErrorCode.UNAUTHORIZED
    assert commit(transfer, preview(transfer, full, scope="memory"))["success"]
    engine.dispose()


def expand_personal_archive(state, memory, count):
    write(memory, "alice", fact("sample", "归档批量原文", user="alice"))
    payload, _ = decode_import(download(state, "alice", "memory"))
    (obj,) = payload["memory_objects"]
    (acc,) = payload["memory_acceptances"]
    (node,) = payload["memories"]
    for key in ("memory_objects", "memory_acceptances", "memories"):
        payload[key] = []
    for i in range(count):
        identity, oid, aid = f"source-{i}", f"object-{i}", f"acceptance-{i}"
        text = f"归档批量原文 {i}"
        payload["memory_objects"].append(dict(obj, id=oid, source_record_id=identity))
        payload["memory_acceptances"].append(dict(acc, id=aid, object_id=oid, source_record_id=identity))
        material = dict(node["material_map"][0], source_record_id=identity, end=len(text))
        payload["memories"].append(
            dict(node, id=f"record-{i}", object_id=oid, acceptance_id=aid, content=text, material_map=[material])
        )
    return encode_archive(payload, {})


@pytest.mark.parametrize("count", [11, 300, 301, 5462])
def test_archive_projection_batches_and_resumes_same_receipt(transfer, tmp_path, monkeypatch, count):
    embedder = EmbeddingAPIFactory.create_interface(
        {"model": "text-embedding-v4", "api_key": "mock", "base_url": "https://bailian.test/v1", "max_attempts": 1}
    )
    http_batches, embedded = [], []

    def respond(request):
        body = json.loads(request.content)
        assert request.url.path == "/v1/embeddings" and body["model"] == "text-embedding-v4"
        texts = body["input"]
        http_batches.append(len(texts))
        if len(texts) > 10:
            return httpx.Response(400)
        if count == 5462 and len(http_batches) == 31:
            return httpx.Response(503)
        embedded.extend(texts)
        return httpx.Response(200, json={"data": [{"index": i, "embedding": [1.0, 0.5]} for i in range(len(texts))]})

    async_client = httpx.AsyncClient
    transport = httpx.MockTransport(respond)
    monkeypatch.setattr(httpx, "AsyncClient", lambda **kwargs: async_client(transport=transport, **kwargs))
    memory, _, engine = make_memory(tmp_path / "large-archive", transfer.sessions, embedder=embedder)
    transfer.service._memory_store = memory.record_store
    view = preview(transfer, expand_personal_archive(transfer, memory, count))
    upsert_sizes = []
    upsert = ChromaMemoryIndex.upsert

    def record_upsert(index, rows, vectors, nodes):
        upsert_sizes.append(len(rows))
        return upsert(index, rows, vectors, nodes)

    monkeypatch.setattr(ChromaMemoryIndex, "upsert", record_upsert)
    http_batches.clear()
    embedded.clear()
    if count == 5462:
        failed = commit(transfer, view)
        assert failed["committed"] and not failed["success"] and failed["failed_phase"] == "index"
        assert len(embedded) == 300
        transfer.service._memory_store = build(
            engine, embedder, replace(CONFIG, embedding_model=embedder.model)
        ).record_store
    receipt = commit(transfer, view)
    assert receipt["success"] and receipt["imported"]["memories"] == count
    assert http_batches and all(0 < size <= 10 for size in http_batches)
    assert len(embedded) == len(set(embedded)) == count
    assert sum(upsert_sizes) == count and max(upsert_sizes) == min(count, 300)
    with engine.connect() as db:
        assert db.exec_driver_sql(
            "SELECT index_state, count(*) FROM agent_memory_records WHERE subject_user_id='bob' GROUP BY index_state"
        ).all() == [("ready", count)]
    assert commit(transfer, view) == receipt
    assert len(decode_import(download(transfer, "bob", "memory"))[0]["memories"]) == count
    engine.dispose()
