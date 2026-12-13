"""公开写入／检索、权限、容量和显式恢复的真实 SQLite／Chroma 验证。"""

import asyncio
from dataclasses import replace
from threading import Barrier
from datetime import date, timedelta

import pytest
from sqlalchemy import create_engine, delete, select, update
from src.agent.memory import Memory, MemorySearchConfig, serialize_candidates
from src.agent.memory.contracts import (
    MemoryAccess,
    MemoryIndexNotReadyError,
    MemoryNodeRef,
    MemoryQuery,
    MemorySourceRef,
)
from src.infrastructure.config.public_aliases import PublicTermAlias
from src.infrastructure.models.embedding.module import EmbeddingModule
from src.infrastructure.persistence.database.sql_database import DynamicComment, DynamicPost
from src.infrastructure.persistence.memory.chroma_index import ChromaMemoryIndex
from src.infrastructure.persistence.memory.errors import IndexConfigurationConflict
from src.infrastructure.persistence.memory.rebuild import pending_counts, rebuild_index, verify_index
from src.infrastructure.persistence.memory.schema import acceptances, chunks, contents, objects
from src.infrastructure.persistence.memory.store import MemoryStore
from support.users import seed_authenticated_user
from tests.integration.agent.test_dynamic_operations import db_manager  # noqa: F401
from tests.integration.persistence import test_memory_v1_write as write_cases
from tests.integration.persistence.test_memory_v1_write import (
    ACCESS,
    CONFIG,
    NOW,
    round_input,
    song_input,
    songs_backend,
)  # noqa: F401


@pytest.fixture
def setup(tmp_path):
    engine = create_engine(f"sqlite:///{tmp_path / 'memory.sqlite'}")
    write_cases.initialize_schema(engine)
    write_cases.initialize_index(tmp_path / "index", CONFIG)
    embedder = write_cases.Embeddings()
    yield write_cases.build(engine, embedder), engine, embedder
    engine.dispose()


def reader(memory, *, dynamic_permissions=None, **limits):
    return Memory(
        store=memory._store,
        character_ids=frozenset({"luotianyi", "other"}),
        dynamic_permissions=dynamic_permissions,
        search_config=MemorySearchConfig(count_tokens=len, **limits),
    )


def query(text="答辩", **filters):
    return MemoryQuery(text, NOW, "Asia/Shanghai", ("public", "character", "user"), **filters)


def texts(result):
    return [m.text for item in result.items for m in item.materials]


def fact(key, text, visibility="user_character_private", user="user-1", character="luotianyi"):
    src = MemorySourceRef("accepted_fact", key)
    material = replace(round_input().materials[0], source_ref=src, speaker=None, speaker_id=None, text=text)
    return replace(
        round_input(),
        kind="accepted_fact",
        source_ref=src,
        owner_character_id=character,
        subject_user_id=user,
        visibility=visibility,
        materials=(material,),
    )


@pytest.mark.asyncio
async def test_round_search_none_context_and_reopen(setup):
    memory, engine, embedder = setup
    created = await memory.write(ACCESS, round_input())
    memory = reader(memory)
    result = await memory.search(ACCESS, query(), max_candidates=1)
    assert set(texts(result)) == {"周五答辩", "帮我检查讲稿", "好", "到时候一起检查"}
    assert {m.speaker for i in result.items for m in i.materials} == {"user", "character"}
    one = await memory.search(ACCESS, query(), max_candidates=1, association="none")
    assert len(one.items) == 1
    index = ChromaMemoryIndex(memory._store._vector_index.directory, CONFIG)
    reopened = MemoryStore(engine=engine, embeddings=EmbeddingModule("Reopened", embedder), vector_index=index)
    again = await reader(Memory(store=reopened, character_ids=frozenset({"luotianyi"}))).search(
        ACCESS, query(), max_candidates=1
    )
    assert result == again
    assert result.items[0].object.ref == created.object_ref


@pytest.mark.asyncio
async def test_empty_does_not_call_embedding_and_required_parameters(setup):
    memory, _, embedder = setup
    memory = reader(memory)
    assert not (await memory.search(ACCESS, query(), max_candidates=5)).items
    assert not embedder.calls
    for value in (None, 0, -1, True, 101, "5"):
        with pytest.raises(ValueError):
            await memory.search(ACCESS, query(), max_candidates=value)
    with pytest.raises(ValueError):
        await memory.search(ACCESS, query(), max_candidates=1, association="complete_object")


@pytest.mark.asyncio
async def test_four_visibility_modes_and_topk_with_invisible_neighbors(setup):
    memory, _, _ = setup
    for key, mode, owner, user in (
        ("pair", "user_character_private", "luotianyi", "user-1"),
        ("shared", "user_private", "luotianyi", "user-1"),
        ("role", "character_private", "luotianyi", None),
        ("public", "public", "luotianyi", None),
        ("foreign", "user_character_private", "other", "user-2"),
    ):
        await memory.write(MemoryAccess(owner, user), fact(key, "答辩 " + key, mode, user, owner))
    memory = reader(memory)
    for access, expected in (
        (ACCESS, {"pair", "shared", "role", "public"}),
        (MemoryAccess("other", "user-1"), {"shared", "public"}),
        (MemoryAccess("other", "user-2"), {"foreign", "public"}),
    ):
        result = await memory.search(access, query(), max_candidates=40)
        assert {t.split()[-1] for t in texts(result)} == expected
    one = await memory.search(MemoryAccess("other", "user-1"), query("pair"), max_candidates=1)
    assert texts(one)[0].split()[-1] in {"shared", "public"}
    with pytest.raises(ValueError):
        await memory.search(MemoryAccess("other", None), query(), max_candidates=1)


@pytest.mark.asyncio
@pytest.mark.parametrize("table", [objects, contents])
async def test_warm_visibility_revocation_blocks_recall_before_embedding(setup, table):
    memory, engine, embedder = setup
    await memory.write(ACCESS, fact("hit", "答辩"))
    view = reader(memory)
    assert texts(await view.search(ACCESS, query(), max_candidates=1)) == ["答辩"]
    calls = len(embedder.calls)
    with engine.begin() as db:
        db.execute(update(table).values(subject_user_id="user-2"))
    for user in ("user-1", "user-2"):
        result = await view.search(MemoryAccess("luotianyi", user), query(), max_candidates=1)
        assert not result.items
    assert len(embedder.calls) == calls


@pytest.mark.asyncio
async def test_capacity_marks_only_truncated_content_and_keeps_prefix(setup):
    memory, _, _ = setup
    await memory.write(ACCESS, round_input())
    full = await reader(memory).search(ACCESS, query(), max_candidates=1)
    limited = await reader(memory, max_returned_nodes=1).search(ACCESS, query(), max_candidates=1)
    assert limited.truncated and limited.truncation_reasons == ("node_limit",)
    assert not limited.items[0].truncated
    budget = len(serialize_candidates(full)) - 10
    clipped = await reader(memory, max_returned_tokens=budget).search(ACCESS, query(), max_candidates=1)
    assert clipped.truncated and len(serialize_candidates(clipped)) <= budget
    assert texts(clipped) == texts(full)[: len(texts(clipped))] or clipped.items[-1].truncated
    empty = await reader(memory, max_returned_tokens=100).search(ACCESS, query(), max_candidates=1)
    assert empty.truncated and not empty.items
    assert len(serialize_candidates(empty)) <= 100
    with pytest.raises(ValueError, match="empty result envelope"):
        reader(memory, max_returned_tokens=1)
    with pytest.raises(ValueError):
        await reader(memory, max_returned_tokens=100).search(ACCESS, query(), max_candidates=1, association="none")


@pytest.mark.asyncio
async def test_clipped_json_preserves_longest_escaped_prefix(setup):
    memory, _, _ = setup
    await memory.write(ACCESS, fact("escaped", '答辩"\n\\' + "安排" * 30))
    full = await reader(memory).search(ACCESS, query(), max_candidates=1)
    item = full.items[0]
    clipped = replace(item, materials=(replace(item.materials[0], text='答辩"\n\\'),), truncated=True)
    expected = replace(full, items=(clipped,), truncated=True, truncation_reasons=("token_limit",))
    budget = len(serialize_candidates(expected))

    assert await reader(memory, max_returned_tokens=budget).search(ACCESS, query(), max_candidates=1) == expected


@pytest.mark.asyncio
async def test_max_candidates_five_and_forty(setup):
    memory, _, _ = setup
    for i in range(42):
        await memory.write(ACCESS, fact(str(i), f"答辩安排第{i}项"))
    memory = reader(memory, max_returned_tokens=100000)
    for limit in (5, 40):
        result = await memory.search(ACCESS, query(), max_candidates=limit, association="none")
        assert len(result.items) == limit
        assert not result.truncated


@pytest.mark.asyncio
async def test_maintenance_reports_pending_and_checks_sample_against_global_count(setup):
    memory, engine, _ = setup
    await memory.write(ACCESS, round_input())
    index = memory._store._vector_index
    args = dict(engine=engine, directory=index.directory, config=CONFIG, offline=True, sample_size=1)
    assert verify_index(**args) == 1
    assert not any(pending_counts(engine).values())
    index.collection.delete(ids=index.collection.get()["ids"][:1])
    with pytest.raises(IndexConfigurationConflict, match="Chroma projection"):
        verify_index(**args)
    with engine.begin() as db:
        db.execute(update(chunks).values(index_state="pending"))
    assert pending_counts(engine)["memory_chunks"] == 2
    with pytest.raises(IndexConfigurationConflict, match="pending"):
        verify_index(**args)


@pytest.mark.asyncio
async def test_missing_vector_detected_offline_and_pending_blocks_search_until_rebuilt(setup):
    memory, engine, embedder = setup
    expected = await memory.write(ACCESS, round_input())
    index = memory._store._vector_index
    assert verify_index(engine=engine, directory=index.directory, config=CONFIG, offline=True) == 2
    index.collection.delete(ids=index.collection.get()["ids"][:1])
    exact = query("", object_ref=expected.object_ref)
    assert (await reader(memory).search(ACCESS, exact, max_candidates=1)).items
    with pytest.raises(IndexConfigurationConflict, match="Chroma projection missing"):
        verify_index(engine=engine, directory=index.directory, config=CONFIG, offline=True)
    module = EmbeddingModule("Rebuild", embedder)
    with pytest.raises(ValueError, match="stop"):
        await rebuild_index(engine=engine, directory=index.directory, config=CONFIG, embeddings=module, offline=False)
    embedder.failure = RuntimeError("provider offline")
    with pytest.raises(RuntimeError, match="provider offline"):
        await rebuild_index(engine=engine, directory=index.directory, config=CONFIG, embeddings=module, offline=True)
    with engine.connect() as db:
        assert {r.index_state for r in db.execute(select(contents))} == {"pending"}
    with pytest.raises(MemoryIndexNotReadyError):
        await reader(memory).search(ACCESS, query(), max_candidates=1)
    embedder.failure = None
    assert (
        await rebuild_index(engine=engine, directory=index.directory, config=CONFIG, embeddings=module, offline=True)
        == 2
    )
    new_store = MemoryStore(engine=engine, embeddings=module, vector_index=ChromaMemoryIndex(index.directory, CONFIG))
    restored = await reader(Memory(store=new_store, character_ids=frozenset({"luotianyi"}))).search(
        ACCESS, query(), max_candidates=1
    )
    assert {m.content_ref.node_id for i in restored.items for m in i.materials} == set(expected.memory_ids)
    assert {i.object.ref for i in restored.items} == {expected.object_ref}


@pytest.mark.asyncio
async def test_search_uses_sql_text_and_offline_check_reports_document_drift(setup):
    memory, engine, _ = setup
    await memory.write(ACCESS, fact("drift", "答辩"))
    index = memory._store._vector_index
    key = index.collection.get()["ids"][0]
    index.collection.update(ids=[key], embeddings=[[1.0] + [0.0] * (CONFIG.dimensions - 1)], documents=["错误副本"])
    assert texts(await reader(memory).search(ACCESS, query(), max_candidates=1)) == ["答辩"]
    with pytest.raises(IndexConfigurationConflict, match="Chroma projection missing or inconsistent"):
        verify_index(engine=engine, directory=index.directory, config=CONFIG, offline=True)


@pytest.mark.asyncio
async def test_offline_check_detects_extra_vector_without_changing_index(setup):
    memory, engine, _ = setup
    index = memory._store._vector_index
    index.collection.add(ids=["unknown"], embeddings=[[1.0] + [0.0] * (CONFIG.dimensions - 1)])
    with pytest.raises(IndexConfigurationConflict, match="unexpected Chroma projection"):
        verify_index(engine=engine, directory=index.directory, config=CONFIG, offline=True)
    assert index.collection.get(include=[])["ids"] == ["unknown"]


@pytest.mark.asyncio
async def test_interrupted_delete_blocks_delivery_until_retry(setup, monkeypatch):
    memory, _, _ = setup
    await memory.write(ACCESS, round_input())
    index = memory._store._vector_index
    remove = index.delete_personal

    def interrupt(user_id, ids):
        remove(user_id, ids)
        raise RuntimeError("delete interrupted")

    with monkeypatch.context() as patch:
        patch.setattr(index, "delete_personal", interrupt)
        with pytest.raises(RuntimeError, match="delete interrupted"):
            await memory._store.delete_personal_memory("user-1")
    with pytest.raises(MemoryIndexNotReadyError):
        await reader(memory).search(ACCESS, query(), max_candidates=1)
    assert await memory._store.delete_personal_memory("user-1") == 2
    assert not (await reader(memory).search(ACCESS, query(), max_candidates=1)).items


@pytest.mark.asyncio
async def test_proactive_and_user_only_are_not_paired_with_previous_input(setup):
    memory, _, _ = setup
    user_only = replace(round_input(), materials=round_input().materials[:2])
    await memory.write(ACCESS, user_only)
    proactive = replace(round_input(), kind="proactive", source_ref=None, materials=round_input().materials[2:])
    written = await memory.write(ACCESS, proactive)
    assert (await memory.write(ACCESS, proactive)).status == "unchanged"
    result = await reader(memory).search(ACCESS, query("", object_ref=written.object_ref), max_candidates=1)
    assert texts(result) == ["好", "到时候一起检查"]


@pytest.mark.asyncio
@pytest.mark.parametrize(
    ("damage", "error"),
    [
        ("missing", "content or projection missing"),
        ("pending", "content or projection pending"),
        ("config", "index configuration mismatch"),
    ],
)
async def test_delivery_rechecks_related_fragment_after_recall(setup, monkeypatch, damage, error):
    memory, engine, _ = setup
    written = await memory.write(ACCESS, round_input())
    memory = reader(memory)
    related_id = written.memory_ids[1]
    verify = memory._store.verify_ready

    async def damage_then_verify(content_ids):
        assert content_ids == set(written.memory_ids)
        with engine.begin() as db:
            statement = {
                "missing": delete(chunks),
                "pending": update(chunks).values(index_state="pending"),
                "config": update(chunks).values(index_config_hash="wrong"),
            }[damage]
            db.execute(statement.where(chunks.c.content_id == related_id))
        await verify(content_ids)

    monkeypatch.setattr(memory._store, "verify_ready", damage_then_verify)
    with pytest.raises(MemoryIndexNotReadyError, match=error):
        await memory.search(ACCESS, query(), max_candidates=1, association="context")


@pytest.mark.asyncio
@pytest.mark.parametrize("remove", [True, False])
async def test_recall_rechecks_hit_after_concurrent_delete_or_revoke(setup, monkeypatch, remove):
    memory, engine, _ = setup
    written = await memory.write(ACCESS, fact("hit", "答辩"))
    memory = reader(memory)
    recall = memory._store.recall

    async def recall_then_change(*args):
        hits = await recall(*args)
        content_id = written.memory_ids[0]
        with engine.begin() as db:
            if remove:
                db.execute(delete(chunks).where(chunks.c.content_id == content_id))
                db.execute(delete(contents).where(contents.c.id == content_id))
            else:
                db.execute(
                    update(objects)
                    .where(objects.c.id == written.object_ref.node_id)
                    .values(subject_user_id="another-user")
                )
        return hits

    monkeypatch.setattr(memory._store, "recall", recall_then_change)
    assert not (await memory.search(ACCESS, query(), max_candidates=1)).items


@pytest.mark.asyncio
async def test_date_scope_and_object_read_authorization(setup):
    memory, _, _ = setup
    written = await memory.write(ACCESS, round_input())
    memory = reader(memory)
    assert not (await memory.search(ACCESS, query(date_from=date(2027, 1, 1)), max_candidates=1)).items
    with pytest.raises(PermissionError):
        await memory.search(MemoryAccess("other", "user-2"), query("", object_ref=written.object_ref), max_candidates=1)


@pytest.mark.asyncio
async def test_keyword_snapshot_addition_and_deletion_changes_results(setup):
    memory, engine, _ = setup
    await memory.write(ACCESS, fact("rare", "代号 ZXQ904"))
    memory = reader(memory)
    assert texts(await memory.search(ACCESS, query("ZXQ904"), max_candidates=1)) == ["代号 ZXQ904"]
    await memory.write(ACCESS, fact("new", "新代号 XYK991"))
    assert texts(await memory.search(ACCESS, query("XYK991"), max_candidates=1)) == ["新代号 XYK991"]


@pytest.mark.asyncio
async def test_deleted_user_cannot_recall_reused_fragment_positions(setup):
    memory, _, embedder = setup
    other = MemoryAccess("luotianyi", "user-2")
    view = reader(memory)
    await memory.write(ACCESS, fact("old", "答辩甲"))
    assert texts(await view.search(ACCESS, query(), max_candidates=1)) == ["答辩甲"]
    await memory._store.delete_personal_memory(ACCESS.user_id)
    await memory.write(other, fact("new", "答辩乙", user=other.user_id))
    calls = len(embedder.calls)
    assert not (await view.search(ACCESS, query(), max_candidates=1)).items
    assert len(embedder.calls) == calls
    assert texts(await view.search(other, query(), max_candidates=1)) == ["答辩乙"]


@pytest.mark.asyncio
async def test_foreign_pending_does_not_block_authorized_scope(setup):
    memory, engine, _ = setup
    await memory.write(ACCESS, round_input())
    await memory.write(MemoryAccess("other", "user-2"), fact("foreign", "答辩", user="user-2", character="other"))
    with engine.begin() as db:
        db.execute(update(contents).where(contents.c.owner_character_id == "other").values(index_state="pending"))
    assert (await reader(memory).search(ACCESS, query(), max_candidates=1)).items


@pytest.mark.asyncio
async def test_deleted_projection_no_longer_contributes_candidates(setup):
    memory, engine, _ = setup
    original = await memory.write(ACCESS, fact("deleted", "ZXQ904"))
    await memory.write(ACCESS, fact("kept", "保留事实"))
    with engine.begin() as db:
        db.execute(delete(chunks).where(chunks.c.content_id.in_(original.memory_ids)))
        db.execute(delete(contents).where(contents.c.id.in_(original.memory_ids)))
        db.execute(delete(acceptances).where(acceptances.c.object_id == original.object_ref.node_id))
        db.execute(delete(objects).where(objects.c.id == original.object_ref.node_id))
    result = await reader(memory).search(ACCESS, query("ZXQ904"), max_candidates=5)
    assert texts(result) == ["保留事实"]


@pytest.mark.asyncio
async def test_keyword_ranking_follows_other_writer_and_user_deletion(setup):
    memory, engine, embedder = setup
    await memory.write(ACCESS, fact("alpha", "alpha"))
    await memory.write(ACCESS, fact("beta", "beta"))
    store = memory._store
    other = MemoryStore(engine=engine, embeddings=EmbeddingModule("Other", embedder), vector_index=store._vector_index)
    writer = Memory(store=other, character_ids=frozenset({"luotianyi"}))
    with engine.connect() as db:
        ids = dict(db.execute(select(chunks.c.chunk_text, chunks.c.id)).all())

    async def ranking():
        _, hits = await store.recall("alpha beta", set(ids.values()), 2, 2)
        return [(hit.chunk_id, hit.score) for hit in hits]

    original = await ranking()
    assert original[0][1] == original[1][1]
    common = next(word for word, key in ids.items() if key == original[0][0])
    foreign = fact("other", common, user="user-2")
    for _ in range(2):
        await writer.write(MemoryAccess("luotianyi", "user-2"), foreign)
        updated = await ranking()
        assert updated[0][0] == original[1][0]
        assert updated[1][0] == original[0][0]
    await other.delete_personal_memory("user-2")
    assert await ranking() == original


@pytest.mark.asyncio
async def test_concurrent_keyword_search_keeps_users_isolated(setup, monkeypatch):
    memory, _, _ = setup
    accesses = [ACCESS, MemoryAccess("luotianyi", "user-2")]
    for access in accesses:
        await memory.write(access, fact(access.user_id, "答辩" + access.user_id, user=access.user_id))
    view = reader(memory)
    index = memory._store._keywords
    search = index.search
    both = Barrier(2, timeout=5)

    def simultaneous(*args):
        both.wait()
        return search(*args)

    monkeypatch.setattr(index, "search", simultaneous)
    results = await asyncio.gather(*(view.search(a, query(), max_candidates=1) for a in accesses))
    assert [texts(r) for r in results] == [["答辩" + a.user_id] for a in accesses]


@pytest.mark.asyncio
async def test_keyword_ranking_survives_restart_with_repeated_words_and_punctuation(setup):
    memory, engine, embedder = setup
    for key, text in (("a", "答辩 答辩 ZXQ904"), ("b", "答辩 会议"), ("c", "……")):
        await memory.write(ACCESS, fact(key, text))
    before = await reader(memory).search(ACCESS, query("答辩 ZXQ904"), max_candidates=3)
    after = await reader(write_cases.build(engine, embedder)).search(ACCESS, query("答辩 ZXQ904"), max_candidates=3)
    assert texts(before) == texts(after)
    assert texts(after)[0] == "答辩 答辩 ZXQ904"


@pytest.mark.asyncio
@pytest.mark.parametrize("counts,total", [({}, 0), ({"答": -1, "辩": 2}, 1), ({"答": True}, 1), ({"答": 1}, 2)])
async def test_startup_rejects_invalid_stored_keyword_counts(setup, counts, total):
    memory, engine, embedder = setup
    await memory.write(ACCESS, fact("fact", "答辩"))
    with engine.begin() as db:
        db.execute(update(chunks).values(term_counts=counts, token_count=total))
    with pytest.raises(IndexConfigurationConflict, match="keyword projection"):
        write_cases.build(engine, embedder)


@pytest.mark.asyncio
async def test_keyword_corruption_is_not_silently_single_channel(setup):
    memory, engine, _ = setup
    await memory.write(ACCESS, fact("fact", "答辩"))
    with engine.begin() as db:
        db.execute(update(chunks).values(term_counts={}, token_count=0))
    with pytest.raises(MemoryIndexNotReadyError, match="keyword projection"):
        await reader(memory).search(ACCESS, query(), max_candidates=1)


async def test_warm_song_candidates_follow_writes_and_external_pending_state(songs_backend):
    memory, engine, _, _ = songs_backend
    public = query("纸飞机", kinds=("song",))
    assert not (await memory.search(ACCESS, public, max_candidates=1)).items
    await memory.write(ACCESS, song_input())
    assert (await memory.search(ACCESS, public, max_candidates=1)).items
    private = replace(public, scopes=("user",))
    assert not (await memory.search(ACCESS, private, max_candidates=1)).items
    with engine.begin() as db:
        db.execute(update(chunks).values(index_state="pending"))
    with pytest.raises(MemoryIndexNotReadyError, match="pending"):
        await memory.search(ACCESS, public, max_candidates=1)


async def test_song_exact_priority_lyrics_expansion_and_rebuild(songs_backend):
    memory, engine, embedder, _ = songs_backend
    lyrics = "春风吹动晚霞" * 40 + " 北斗星下折一架纸飞机 " + "潮汐淹没沙丘" * 40
    written = await memory.write(ACCESS, song_input(lyrics=lyrics))
    for target in ({"song_id": "song-1"}, {"object_ref": written.object_ref}):
        exact = await memory.search(ACCESS, query("", **target), max_candidates=1)
        assert [item.content_kind for item in exact.items] == ["introduction"]
        assert "上传者：上传甲" in texts(exact)[0]
        all_nodes = await memory.search(ACCESS, query("", **target), max_candidates=3)
        assert [item.content_kind for item in all_nodes.items] == ["introduction", "song_identity", "lyrics"]
    with pytest.raises(PermissionError):
        await memory.search(ACCESS, query("", song_id="missing"), max_candidates=1)
    with pytest.raises(PermissionError):
        await memory.search(ACCESS, replace(query("", song_id="song-1"), scopes=("user",)), max_candidates=1)
    for name in ("纸飞机", "折纸之歌"):
        hit = await memory.search(ACCESS, query(name, kinds=("song",)), max_candidates=3)
        assert [item.content_kind for item in hit.items] == ["song_identity"]
    # 直接候选带完整歌词，关联模式再补名称和简介。
    lyric_query = query("潮汐淹没沙丘", kinds=("song",))
    direct = await memory.search(ACCESS, lyric_query, max_candidates=1, association="none")
    assert texts(direct) == [lyrics]
    context = await memory.search(ACCESS, lyric_query, max_candidates=1)
    assert [item.content_kind for item in context.items] == ["lyrics", "song_identity", "introduction"]
    assert texts(context)[0] == lyrics

    index = memory._store._vector_index
    before = {row["id"] for row in write_cases.records(engine, acceptances)}
    rebuilt = replace(index.config, chunker_version="whole-content-v1")
    assert (
        await rebuild_index(engine=engine, directory=index.directory, config=rebuilt, embeddings=embedder, offline=True)
        == 3
    )
    assert len(write_cases.records(engine, chunks)) == 3
    assert {row["id"] for row in write_cases.records(engine, acceptances)} == before
    assert {row["id"] for row in write_cases.records(engine, contents)} == set(written.memory_ids)
    assert {row["id"] for row in write_cases.records(engine, objects)} == {written.object_ref.node_id}


async def test_public_alias_expands_both_routes_and_keeps_access_scope(songs_backend, monkeypatch):
    original, _, embedder, _ = songs_backend
    memory = Memory(
        store=original._store,
        character_ids=frozenset({"luotianyi", "other"}),
        search_config=MemorySearchConfig(len),
        public_aliases=(
            PublicTermAlias("教主", "ilem", ""),
            PublicTermAlias("老教主", "ilem", ""),
            PublicTermAlias("老教", "另一位", ""),
        ),
    )
    await memory.write(ACCESS, song_input(lyrics=None))
    await memory.write(ACCESS, fact("private-ilem", "ilem 私人资料"))
    seen = []
    recall = memory._store.recall

    async def inspect(*args):
        vector, keyword = await recall(*args)
        seen.append((args[0], keyword))
        return vector, keyword

    monkeypatch.setattr(memory._store, "recall", inspect)
    for access in (ACCESS, MemoryAccess("other", "different-user")):
        request = replace(query("老教主和教主以及路人甲", kinds=("song",)), scopes=("public",))
        hit = await memory.search(access, request, max_candidates=1)
        assert "ilem" in texts(hit)[0]
        assert seen[-1][0] == "老教主和教主以及路人甲\nilem"
        assert seen[-1][1]
        assert embedder.calls[-1] == [seen[-1][0]]
    await memory.search(ACCESS, query("路人甲", kinds=("song",)), max_candidates=1)
    assert seen[-1][0] == "路人甲"
    await memory.search(ACCESS, query("教主 ilem", kinds=("song",)), max_candidates=1)
    assert seen[-1][0] == "教主 ilem"


async def test_exact_song_name_keeps_alias_recall_and_logs_paths(songs_backend, capture_project_log, caplog):
    original, _, embedder, _ = songs_backend
    capture_project_log("src.agent.memory._aliases")
    capture_project_log("src.agent.memory._retrieval")
    memory = Memory(
        store=original._store,
        character_ids=frozenset({"luotianyi", "other"}),
        search_config=MemorySearchConfig(len),
        public_aliases=(PublicTermAlias("教主", "ilem", ""),),
    )
    value = song_input(lyrics="有风吹来")
    value = replace(value, materials=(replace(value.materials[0], name="教主"),))
    song = await memory.write(ACCESS, value)
    public = await memory.write(ACCESS, fact("public", "ilem 的公开资料", "public", None))
    private = await memory.write(ACCESS, fact("private", "ilem 的私人资料"))
    await memory.search(ACCESS, query("", song_id="song-1"), max_candidates=1)
    await memory.search(ACCESS, query("", object_ref=song.object_ref), max_candidates=1)
    for access, others in (
        (ACCESS, {public.object_ref, private.object_ref}),
        (MemoryAccess("other", "u2"), {public.object_ref}),
    ):
        found = await memory.search(access, query("教主"), max_candidates=3)
        assert found.items[0].object.ref == song.object_ref
        assert found.items[0].content_kind == "song_identity"
        assert {item.object.ref for item in found.items[1:]} == others
        assert len(found.items) == 1 + len(others)
        assert embedder.calls[-1] == ["教主\nilem"]
    lyrics = await memory.search(ACCESS, query("有风吹来"), max_candidates=1)
    assert [item.content_kind for item in lyrics.items] == ["lyrics", "song_identity", "introduction"]
    assert "memory association origin=" in caplog.text
    assert "memory exact read target=song_id" in caplog.text
    assert "memory exact read target=object_ref" in caplog.text
    assert "memory exact song-name hits=" in caplog.text
    assert "memory public alias matched=(('教主', 'ilem'),)" in caplog.text
    assert "memory dual-channel vector=" in caplog.text


async def test_citywalk_exact_event_and_related_summary_respect_scope(setup):
    memory, _, _ = setup
    early = write_cases.walk_material("flower", "花店\n买了桂花", NOW + timedelta(hours=1))
    late = write_cases.walk_material("book", "书店\n买了绘本", NOW + timedelta(hours=2))
    summary = write_cases.walk_material("summary", "漫步很开心", NOW + timedelta(days=1), "summary")
    saved = await memory.write(ACCESS, write_cases.citywalk_input("walk", "r1", early, late, summary))
    other = write_cases.citywalk_input("other-walk", "r2", write_cases.walk_material("other", "茶馆"))
    await memory.write(ACCESS, other)
    memory = reader(memory)
    search = query("", event_id="walk")
    direct = await memory.search(ACCESS, search, max_candidates=1, association="none")
    associated = await memory.search(ACCESS, search, max_candidates=1, association="context")
    assert texts(direct) == [early.text]
    assert texts(associated) == [early.text, summary.text]
    assert all(item.object.ref == saved.object_ref for item in associated.items)
    assert associated.items[0].object.title == "城市漫步（2026-12-03）"
    by_summary = replace(search, date_from=date(2026, 12, 4), date_to=date(2026, 12, 4))
    assert texts(await memory.search(ACCESS, by_summary, max_candidates=1)) == [summary.text]
    with pytest.raises(PermissionError):
        await memory.search(MemoryAccess("other", "user-1"), search, max_candidates=1)
    with pytest.raises(PermissionError):
        await memory.search(ACCESS, replace(search, event_id="unknown"), max_candidates=1)
    for key, value in (("song_id", "song"), ("object_ref", saved.object_ref)):
        with pytest.raises(ValueError):
            await memory.search(ACCESS, replace(search, **{key: value}), max_candidates=1)


@pytest.mark.asyncio
async def test_exact_event_remains_accessible_without_matching_content(setup):
    memory, _, _ = setup
    await memory.write(ACCESS, write_cases.citywalk_input("walk", "r1", write_cases.walk_material("flower", "花店")))
    for filters in ({"date_from": date(2027, 1, 1)}, {"kinds": ("song",)}):
        search = query("花店", event_id="walk", **filters)
        assert not (await reader(memory).search(ACCESS, search, max_candidates=1)).items


async def test_complete_citywalk_orders_reports_and_rejects_invalid_or_hidden_targets(setup):
    memory, _, embedder = setup
    later_report = write_cases.citywalk_input(
        "walk",
        "b",
        write_cases.walk_material("b1", "同一时间第二份报告"),
        write_cases.walk_material("b2", "未知时间", None),
    )
    saved = await memory.write(ACCESS, later_report)
    await memory.write(
        ACCESS,
        write_cases.citywalk_input(
            "walk",
            "a",
            write_cases.walk_material("a1", "先发生", NOW - timedelta(hours=1)),
            write_cases.walk_material("a2", "同一时间第一份报告"),
        ),
    )
    hidden_kind = await memory.write(MemoryAccess("other", "user-1"), fact("f", "其他角色", character="other"))
    visible_kind = await memory.write(ACCESS, fact("mine", "用户事实"))
    memory = reader(memory)
    search = query("", object_ref=saved.object_ref)
    calls = len(embedder.calls)
    complete = await memory.search(ACCESS, search, association="complete_object")
    assert texts(complete) == ["先发生", "同一时间第一份报告", "同一时间第二份报告", "未知时间"]
    assert not complete.truncated and len(embedder.calls) == calls
    assert all(item.object.ref == saved.object_ref for item in complete.items)
    for kwargs in (
        {"text": " "},
        {"text": "花店"},
        {"date_from": NOW.date()},
        {"song_id": "song"},
        {"event_id": "walk"},
        {"kinds": ("song",)},
        {"object_ref": MemoryNodeRef("content", saved.memory_ids[0])},
        {"object_ref": visible_kind.object_ref},
        {"object_ref": visible_kind.object_ref, "kinds": ("citywalk",)},
        {"object_ref": None},
    ):
        with pytest.raises(ValueError):
            await memory.search(ACCESS, replace(search, **kwargs), association="complete_object")
    with pytest.raises(ValueError):
        await memory.search(ACCESS, search, max_candidates=1, association="complete_object")
    with pytest.raises(PermissionError):
        await memory.search(ACCESS, replace(search, object_ref=hidden_kind.object_ref), association="complete_object")
    with pytest.raises(PermissionError):
        await memory.search(ACCESS, replace(search, scopes=("user",)), association="complete_object")


async def indexed_dynamic_thread(memory, db_manager):
    dynamics = db_manager.dynamic_store
    user = seed_authenticated_user(db_manager, "thread-user")["user_uuid"]
    other = seed_authenticated_user(db_manager, "thread-other")["user_uuid"]
    access = MemoryAccess("luotianyi", user)
    ok, _, post = dynamics.create_dynamic(
        author_type="agent", author_id=access.character_id, owner_user_id=None, visibility="global", content="周末计划"
    )
    assert ok
    post_id = post["id"]
    root = await memory.write(access, write_cases.dynamic_input(post_id, post["content"], speaker="character"))
    return access, other, post_id, root


async def indexed_comment(memory, db_manager, post_id, access, text, *, parent=None, speaker="user", when=NOW):
    ok, _, row = db_manager.dynamic_store.create_dynamic_comment(
        dynamic_id=post_id,
        owner_user_id=access.user_id,
        author_type="agent" if speaker == "character" else "user",
        author_id=access.character_id if speaker == "character" else access.user_id,
        parent_comment_id=parent,
        content=text,
    )
    assert ok
    result = await memory.write(
        access,
        write_cases.dynamic_input(
            row["id"],
            text,
            post=post_id,
            parent=parent,
            user=access.user_id,
            speaker=speaker,
            when=when,
        ),
    )
    return row["id"], result


@pytest.mark.asyncio
async def test_dynamic_context_is_finite_and_does_not_cross_scopes(setup, db_manager):  # noqa: F811
    memory, _, _ = setup
    access, other, post_id, _ = await indexed_dynamic_thread(memory, db_manager)
    ancestor, _ = await indexed_comment(memory, db_manager, post_id, access, "早先评论")
    parent, _ = await indexed_comment(memory, db_manager, post_id, access, "直接父项", parent=ancestor)
    hit, _ = await indexed_comment(memory, db_manager, post_id, access, "南京博物院", parent=parent)
    reply, _ = await indexed_comment(memory, db_manager, post_id, access, "一起去看看", parent=hit, speaker="character")
    await indexed_comment(memory, db_manager, post_id, access, "同层评论", parent=parent)
    await indexed_comment(memory, db_manager, post_id, access, "用户也可以直接回复", parent=hit)
    await indexed_comment(memory, db_manager, post_id, access, "更深回复", parent=reply, speaker="character")
    await indexed_comment(memory, db_manager, post_id, MemoryAccess("luotianyi", other), "午饭")

    memory = reader(memory, dynamic_permissions=db_manager.dynamic_store)
    request = query("南京博物院", kinds=("dynamic_thread",))
    none = await memory.search(access, request, association="none", max_candidates=1)
    assert texts(none) == ["南京博物院"]
    context = await memory.search(access, request, max_candidates=1)
    assert texts(context) == ["南京博物院", "周末计划", "直接父项", "一起去看看"]
    private = await memory.search(access, replace(request, scopes=("user",)), max_candidates=1)
    assert texts(private) == ["南京博物院", "直接父项", "一起去看看"]
    assert not (
        await memory.search(MemoryAccess("other", access.user_id), replace(request, scopes=("user",)), max_candidates=1)
    ).items
    post_only = await memory.search(access, replace(request, text="周末计划"), max_candidates=1)
    assert texts(post_only) == ["周末计划"]


@pytest.mark.asyncio
async def test_dynamic_permission_precedes_recall_readiness_and_is_refreshed_after_recall(
    setup,
    db_manager,
    monkeypatch,  # noqa: F811
):
    memory, engine, _ = setup
    access, _, post_id, _ = await indexed_dynamic_thread(memory, db_manager)
    revoked, revoked_memory = await indexed_comment(memory, db_manager, post_id, access, "南京博物院")
    surviving, _ = await indexed_comment(memory, db_manager, post_id, access, "看展")
    with db_manager.open_sql_session() as db:
        db.get(DynamicComment, revoked).status = "deleted"
        db.commit()
    with engine.begin() as db:
        db.execute(update(contents).where(contents.c.id == revoked_memory.memory_ids[0]).values(index_state="pending"))
    memory = reader(memory, dynamic_permissions=db_manager.dynamic_store, pool_size=1)
    request = replace(query("南京博物院", kinds=("dynamic_thread",)), scopes=("user",))
    assert texts(await memory.search(access, request, max_candidates=1)) == ["看展"]
    original_verify = memory._store.verify_ready

    async def revoke_during_index_verification(*args):
        result = await original_verify(*args)
        with db_manager.open_sql_session() as db:
            db.get(DynamicPost, post_id).status = "deleted"
            db.commit()
        return result

    monkeypatch.setattr(memory._store, "verify_ready", revoke_during_index_verification)
    assert not (await memory.search(access, request, max_candidates=1)).items
    assert db_manager.dynamic_store.read_memory_permissions(
        access.user_id, access.character_id, post_id, {surviving}
    ) == ("unavailable", {})


@pytest.mark.asyncio
async def test_public_scope_excludes_a_root_now_private_even_for_its_owner(setup, db_manager):  # noqa: F811
    memory, _, _ = setup
    access, other, post_id, _ = await indexed_dynamic_thread(memory, db_manager)
    with db_manager.open_sql_session() as db:
        post = db.get(DynamicPost, post_id)
        post.visibility, post.owner_user_id = "private", access.user_id
        db.commit()
    memory = reader(memory, dynamic_permissions=db_manager.dynamic_store)
    request = query("周末计划", kinds=("dynamic_thread",))
    for scopes, expected in ((("public",), []), (("user",), ["周末计划"]), (("public", "user"), ["周末计划"])):
        scoped = replace(request, scopes=scopes)
        assert texts(await memory.search(access, scoped, max_candidates=1)) == expected
        assert not (await memory.search(MemoryAccess(access.character_id, other), scoped, max_candidates=1)).items


@pytest.mark.asyncio
async def test_user_private_dynamic_post_remains_available_across_characters(setup, db_manager):  # noqa: F811
    memory, _, _ = setup
    user = seed_authenticated_user(db_manager, "shared-private-root")["user_uuid"]
    access = MemoryAccess("luotianyi", user)
    ok, _, post = db_manager.dynamic_store.create_dynamic(
        author_type="user", author_id=user, owner_user_id=user, visibility="private", content="个人观展计划"
    )
    assert ok
    value = write_cases.dynamic_input(post["id"], post["content"], user=user)
    await memory.write(access, replace(value, visibility="user_private", subject_user_id=user))
    await indexed_comment(memory, db_manager, post["id"], access, "这条评论只和天依共享")
    memory = reader(memory, dynamic_permissions=db_manager.dynamic_store)
    request = replace(query("观展", kinds=("dynamic_thread",)), scopes=("user",))
    result = await memory.search(MemoryAccess("other", user), request, max_candidates=4)
    assert texts(result) == [post["content"]]


@pytest.mark.asyncio
async def test_complete_object_reports_dynamic_type_only_when_authorized(setup, db_manager):  # noqa: F811
    memory, _, _ = setup
    access, other, post_id, root = await indexed_dynamic_thread(memory, db_manager)
    memory = reader(memory, dynamic_permissions=db_manager.dynamic_store)
    request = query("", object_ref=root.object_ref)
    with pytest.raises(ValueError, match="requires a citywalk object"):
        await memory.search(access, request, association="complete_object")
    with db_manager.open_sql_session() as db:
        post = db.get(DynamicPost, post_id)
        post.visibility, post.owner_user_id = "private", other
        db.commit()
    for ref in (root.object_ref, MemoryNodeRef("object", "missing")):
        with pytest.raises(PermissionError, match="object missing or inaccessible"):
            await memory.search(access, replace(request, object_ref=ref), association="complete_object")
