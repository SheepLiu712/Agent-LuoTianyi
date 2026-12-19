"""通过写入入口和持久化结果验证 #483 的写入切片，不代表检索已验收。"""

import asyncio
import sqlite3
from contextlib import closing
from dataclasses import replace
from datetime import date, datetime, timedelta, timezone
from pathlib import Path

import pytest
from sqlalchemy import create_engine, func, select
from sqlalchemy.orm import Session
from src.agent.memory import Memory, MemorySearchConfig
from src.agent.memory.contracts import (
    DynamicReplyInput,
    MemoryAccess,
    MemoryConflictError,
    MemoryIndexNotReadyError,
    MemoryInput,
    MemoryQuery,
    MemorySourceRef,
    SongMemoryMaterial,
    TextMemoryMaterial,
)
from src.infrastructure.models.embedding.module import EmbeddingModule
from src.infrastructure.persistence.memory.chroma_index import ChromaMemoryIndex, IndexConfig, initialize_index
from src.infrastructure.persistence.memory.chunking import SONG_WINDOWS, TURN_WINDOWS
from src.infrastructure.persistence.memory.errors import IndexConfigurationConflict
from src.infrastructure.persistence.memory.rebuild import rebuild_index
from src.infrastructure.persistence.memory.schema import (
    acceptances,
    contents,
    initialize_schema,
    objects,
)
from src.infrastructure.persistence.memory.schema import (
    chunks as fragments,
)
from src.infrastructure.persistence.memory.store import MemoryStore
from src.infrastructure.persistence.song_knowledge import Song, SongRows, migrate_song_database, open_song_database

NOW = datetime(2026, 12, 3, tzinfo=timezone.utc)
ACCESS = MemoryAccess("luotianyi", "user-1")


class Embeddings:
    """仅控制模型边界，以检验存储、失败和重试；不作为语义召回证据。"""

    model = "test-model"

    def __init__(self):
        self.calls = []
        self.failure = None

    async def aembed_documents(self, texts):
        self.calls.append(texts)
        if self.failure:
            raise self.failure
        return [[3.0, 4.0] for _ in texts]


def message(key, speaker, text, speaker_id=None):
    return TextMemoryMaterial(
        source_ref=MemorySourceRef("chat_message", key),
        speaker=speaker,
        speaker_id=speaker_id or ("user-1" if speaker == "user" else "luotianyi"),
        text=text,
        occurred_at=NOW,
        citywalk_role=None,
    )


def round_input():
    return MemoryInput(
        kind="chat_round",
        source_ref=MemorySourceRef("chat_round", "r1"),
        owner_character_id="luotianyi",
        subject_user_id="user-1",
        visibility="user_character_private",
        occurred_at=NOW,
        materials=(
            message("u1", "user", "周五答辩"),
            message("u2", "user", "帮我检查讲稿"),
            message("a1", "character", "好"),
            message("a2", "character", "到时候一起检查"),
        ),
        event_id=None,
        dynamic_link=None,
    )


CONFIG = IndexConfig("test-model", 2, "test-memory")


def build(engine, embedder, config=CONFIG):
    index = ChromaMemoryIndex(Path(engine.url.database).parent / "index", config)
    store = MemoryStore(engine=engine, embeddings=EmbeddingModule("MemoryStore", embedder), vector_index=index)
    return Memory(store=store, character_ids=frozenset({"luotianyi", "other"}))


@pytest.fixture
def setup(tmp_path):
    engine = create_engine(f"sqlite:///{tmp_path / 'memory.sqlite'}")
    initialize_schema(engine)
    initialize_index(tmp_path / "index", CONFIG)
    embedder = Embeddings()
    memory = build(engine, embedder)
    yield memory, engine, embedder
    engine.dispose()


def records(engine, table):
    with engine.connect() as db:
        return db.execute(select(table)).mappings().all()


def test_round_persists_two_sides_and_survives_reopen_without_chat_tables(setup):
    memory, engine, embedder = setup
    value = round_input()
    first = asyncio.run(memory.write(ACCESS, value))
    nodes = sorted(records(engine, contents), key=lambda row: row["position"])
    assert first.status == "created"
    assert [n["id"] for n in nodes] == list(first.memory_ids)
    assert [n["content"] for n in nodes] == ["周五答辩\n帮我检查讲稿", "好\n到时候一起检查"]
    assert [m["position"] for n in nodes for m in n["material_map"]] == [0, 1, 2, 3]
    assert nodes[1]["material_map"][1]["source_record_id"] == "a2"
    assert nodes[1]["material_map"][1]["speaker_id"] == "luotianyi"
    assert len(records(engine, acceptances)) == 1
    assert all(n["object_id"] == first.object_ref.node_id for n in nodes)
    projected = records(engine, fragments)
    assert len(projected) == 2
    vectors = memory._store._vector_index.collection.get(include=["embeddings"])["embeddings"]
    assert len(vectors) == 2
    assert all(list(vector) == pytest.approx([0.6, 0.8]) for vector in vectors)
    assert "vector" not in fragments.c
    hits = memory._store._vector_index.collection.query(query_embeddings=[[0.6, 0.8]], n_results=2)
    assert set(hits["ids"][0]) == {row["id"] for row in projected}
    assert any("答辩" in row["term_counts"] for row in projected)
    assert records(engine, contents)[0]["index_state"] == "ready"
    url = engine.url
    engine.dispose()
    reopened = create_engine(url)
    try:
        again = asyncio.run(build(reopened, embedder).write(ACCESS, value))
        assert again.memory_ids == first.memory_ids
        assert again.object_ref == first.object_ref
        assert again.status == "unchanged"
        assert len(embedder.calls) == 1
    finally:
        reopened.dispose()


def test_user_only_and_proactive_preserve_supplied_authors(setup):
    memory, engine, _ = setup
    value = round_input()
    asyncio.run(memory.write(ACCESS, replace(value, materials=value.materials[:2])))
    proactive = replace(
        value,
        kind="proactive",
        source_ref=None,
        materials=(
            message("p1", "character", "今天路过一家花店", "other"),
            message("p2", "character", "花开得很好", "other"),
        ),
    )
    first = asyncio.run(memory.write(ACCESS, proactive))
    retry = asyncio.run(memory.write(ACCESS, proactive))
    assert first.memory_ids == retry.memory_ids
    assert len(records(engine, objects)) == 2
    node = next(n for n in records(engine, contents) if n["object_id"] == first.object_ref.node_id)
    assert node["content"] == "今天路过一家花店\n花开得很好"
    assert all(m["speaker_id"] == "other" for m in node["material_map"])


@pytest.mark.parametrize(
    "visibility,subject",
    [
        ("user_character_private", "user-1"),
        ("user_private", "user-1"),
        ("character_private", None),
        ("public", None),
    ],
)
def test_fact_preserves_scope_and_source(setup, visibility, subject):
    memory, engine, _ = setup
    material = TextMemoryMaterial(MemorySourceRef("accepted_fact", "f1"), None, None, "教主指 ilem", NOW, None)
    value = replace(
        round_input(),
        kind="accepted_fact",
        source_ref=material.source_ref,
        visibility=visibility,
        subject_user_id=subject,
        materials=(material,),
    )
    asyncio.run(memory.write(ACCESS, value))
    saved = records(engine, objects)[0]
    assert saved["visibility"] == visibility
    assert saved["subject_user_id"] == subject
    assert records(engine, contents)[0]["content"] == "教主指 ilem"
    assert "payload" not in saved


def test_conflicting_retry_leaves_original_unchanged(setup):
    memory, engine, embedder = setup
    value = round_input()
    asyncio.run(memory.write(ACCESS, value))
    altered = replace(value, materials=(replace(value.materials[0], text="周六答辩"), *value.materials[1:]))
    for conflict in (altered, replace(value, occurred_at=NOW.replace(day=4))):
        with pytest.raises(MemoryConflictError):
            asyncio.run(memory.write(ACCESS, conflict))
    assert len(records(engine, objects)) == 1
    assert len(records(engine, contents)) == 2
    assert len(embedder.calls) == 1


@pytest.mark.parametrize(
    "change,error",
    [
        ({"materials": ()}, ValueError),
        ({"materials": []}, TypeError),
        ({"visibility": "private"}, ValueError),
        ({"subject_user_id": "user-2"}, PermissionError),
        ({"owner_character_id": "other"}, PermissionError),
        ({"source_ref": MemorySourceRef("chat_round", " ")}, ValueError),
        ({"source_ref": MemorySourceRef("chat_message", "r1")}, ValueError),
        ({"occurred_at": datetime(2026, 12, 3)}, ValueError),
        ({"event_id": "event"}, ValueError),
        ({"kind": "song"}, ValueError),
    ],
)
def test_invalid_input_fails_before_persistence_or_model_call(setup, change, error):
    memory, engine, embedder = setup
    with pytest.raises(error):
        asyncio.run(memory.write(ACCESS, replace(round_input(), **change)))
    assert records(engine, objects) == []
    assert embedder.calls == []


@pytest.mark.parametrize(
    "materials",
    [
        (message("a1", "character", "只有角色"),),
        (replace(message("u1", "user", "正文"), speaker_id=None),),
        (replace(message("u1", "user", "正文"), speaker=None),),
        (message("u1", "user", "重复"), message("u1", "user", "重复")),
    ],
)
def test_invalid_material_combinations(setup, materials):
    memory, engine, _ = setup
    with pytest.raises((TypeError, ValueError)):
        asyncio.run(memory.write(ACCESS, replace(round_input(), materials=materials)))
    assert records(engine, objects) == []


def test_embedding_failure_preserves_pending_source_and_retry_finishes(setup):
    memory, engine, embedder = setup
    embedder.failure = RuntimeError("provider failure")
    with pytest.raises(RuntimeError, match="provider failure"):
        asyncio.run(memory.write(ACCESS, round_input()))
    before = records(engine, objects)[0]
    assert records(engine, contents)[0]["index_state"] == "pending"
    assert len(records(engine, contents)) == 2
    assert all(r["index_state"] == "pending" for r in records(engine, fragments))
    embedder.failure = None
    result = asyncio.run(build(engine, embedder).write(ACCESS, round_input()))
    assert result.object_ref.node_id == before["id"]
    assert records(engine, contents)[0]["index_state"] == "ready"
    assert len(records(engine, fragments)) == 2


def test_failed_projection_transaction_can_be_retried(setup):
    from sqlalchemy import event

    memory, engine, _ = setup

    def fail_terms(conn, cursor, statement, parameters, context, executemany):
        if statement.startswith("UPDATE agent_memory_records"):
            raise RuntimeError("disk write failure")

    event.listen(engine, "before_cursor_execute", fail_terms)
    try:
        with pytest.raises(RuntimeError, match="disk write failure"):
            asyncio.run(memory.write(ACCESS, round_input()))
    finally:
        event.remove(engine, "before_cursor_execute", fail_terms)
    vector_ids = set(memory._store._vector_index.collection.get()["ids"])
    assert len(vector_ids) == 2
    assert all(r["index_state"] == "pending" for r in records(engine, fragments))
    assert records(engine, contents)[0]["index_state"] == "pending"
    asyncio.run(memory.write(ACCESS, round_input()))
    assert records(engine, contents)[0]["index_state"] == "ready"
    assert set(memory._store._vector_index.collection.get()["ids"]) == vector_ids
    assert len(records(engine, acceptances)) == 1


def test_concurrent_identical_writes_converge(setup):
    memory, engine, _ = setup

    async def run():
        return await asyncio.gather(*(memory.write(ACCESS, round_input()) for _ in range(6)))

    results = asyncio.run(run())
    assert len({r.object_ref for r in results}) == 1
    assert sum(r.status == "created" for r in results) == 1
    with engine.connect() as db:
        assert db.scalar(select(func.count()).select_from(objects)) == 1
        assert db.scalar(select(func.count()).select_from(contents)) == 2
        assert db.scalar(select(func.count()).select_from(fragments)) == 2


def test_changed_index_configuration_is_rejected(setup):
    _, engine, embedder = setup
    with pytest.raises(IndexConfigurationConflict):
        build(engine, embedder, replace(CONFIG, embedding_model="different-model"))


@pytest.mark.parametrize(
    "response", [[], [[1, 2]], [[0, 0], [3, 4]], [[float("nan"), 1], [3, 4]], [[1, 2, 3], [3, 4]], [[True, 1], [3, 4]]]
)
def test_invalid_embedding_response_never_marks_index_ready(setup, response):
    memory, engine, embedder = setup

    async def invalid(texts):
        return response

    embedder.aembed_documents = invalid
    with pytest.raises(ValueError):
        asyncio.run(memory.write(ACCESS, round_input()))
    assert records(engine, contents)[0]["index_state"] == "pending"
    assert all(r["index_state"] == "pending" for r in records(engine, fragments))


def test_cancellation_after_canonical_commit_preserves_retryable_input(setup):
    memory, engine, embedder = setup
    embedder.failure = asyncio.CancelledError()
    with pytest.raises(asyncio.CancelledError):
        asyncio.run(memory.write(ACCESS, round_input()))
    assert records(engine, contents)[0]["index_state"] == "pending"
    assert len(records(engine, contents)) == 2
    embedder.failure = None
    asyncio.run(memory.write(ACCESS, round_input()))
    assert records(engine, contents)[0]["index_state"] == "ready"


def test_unknown_character_cannot_write(setup):
    memory, engine, embedder = setup
    with pytest.raises(PermissionError):
        asyncio.run(
            memory.write(
                MemoryAccess("unconfigured", "user-1"), replace(round_input(), owner_character_id="unconfigured")
            )
        )
    assert records(engine, objects) == []
    assert embedder.calls == []


@pytest.mark.parametrize("partial", [False, True])
def test_chroma_failure_retries_stable_fragment_ids(setup, monkeypatch, partial):
    memory, engine, embedder = setup
    original = memory._store._vector_index.upsert

    def fail(rows, vectors, nodes):
        if partial:
            original(rows[:1], vectors[:1], nodes)
        raise RuntimeError("Chroma write failure")

    with monkeypatch.context() as patch:
        patch.setattr(memory._store._vector_index, "upsert", fail)
        with pytest.raises(RuntimeError, match="Chroma write failure"):
            asyncio.run(memory.write(ACCESS, round_input()))
    assert memory._store._vector_index.collection.count() == int(partial)
    assert len(records(engine, acceptances)) == 1
    assert len(records(engine, contents)) == 2
    assert all(n["index_state"] == "pending" for n in records(engine, contents))
    expected_ids = {r["id"] for r in records(engine, fragments)}
    restarted = build(engine, embedder)
    result = asyncio.run(restarted.write(ACCESS, round_input()))
    assert result.status == "unchanged"
    assert set(restarted._store._vector_index.collection.get()["ids"]) == expected_ids
    assert all(n["index_state"] == "ready" for n in records(engine, contents))
    assert len(records(engine, acceptances)) == 1


def test_source_transaction_failure_does_not_leave_half_round(setup):
    from sqlalchemy import event

    memory, engine, embedder = setup

    def fail_content(conn, cursor, statement, parameters, context, executemany):
        if statement.startswith("INSERT INTO agent_memory_records"):
            raise RuntimeError("canonical transaction failure")

    event.listen(engine, "before_cursor_execute", fail_content)
    try:
        with pytest.raises(RuntimeError, match="canonical transaction failure"):
            asyncio.run(memory.write(ACCESS, round_input()))
    finally:
        event.remove(engine, "before_cursor_execute", fail_content)
    for table in (objects, acceptances, contents, fragments):
        assert records(engine, table) == []
    assert embedder.calls == []
    assert memory._store._vector_index.collection.count() == 0
    asyncio.run(memory.write(ACCESS, round_input()))
    assert len(records(engine, acceptances)) == 1


def test_four_tables_foreign_keys_and_no_duplicate_material_text(setup):
    from sqlalchemy import inspect, update
    from sqlalchemy.exc import IntegrityError

    memory, engine, _ = setup
    asyncio.run(memory.write(ACCESS, round_input()))
    assert set(inspect(engine).get_table_names()) == {
        "memory_objects",
        "memory_acceptances",
        "agent_memory_records",
        "memory_chunks",
    }
    for node in records(engine, contents):
        for material in node["material_map"]:
            assert "text" not in material
            assert node["content"][material["start"] : material["end"]] in (
                "周五答辩",
                "帮我检查讲稿",
                "好",
                "到时候一起检查",
            )
    with pytest.raises(IntegrityError), engine.begin() as db:
        db.execute(update(contents).values(object_id="nonexistent-object"))
    with pytest.raises(IntegrityError), engine.begin() as db:
        db.execute(update(fragments).values(content_id="nonexistent-content"))


def test_pending_source_conflict_does_not_change_original(setup):
    memory, engine, embedder = setup
    embedder.failure = RuntimeError("offline")
    with pytest.raises(RuntimeError):
        asyncio.run(memory.write(ACCESS, round_input()))
    original = records(engine, acceptances)[0]["input_hash"]
    changed = replace(round_input(), materials=(message("u1", "user", "换了内容"),))
    with pytest.raises(MemoryConflictError):
        asyncio.run(memory.write(ACCESS, changed))
    assert records(engine, acceptances)[0]["input_hash"] == original
    assert len(records(engine, contents)) == 2
    assert len(embedder.calls) == 1


def test_missing_ready_vector_is_not_reported_as_success(setup):
    memory, engine, _ = setup
    asyncio.run(memory.write(ACCESS, round_input()))
    fragment = records(engine, fragments)[0]
    memory._store._vector_index.collection.delete(ids=[fragment["id"]])
    with pytest.raises(MemoryIndexNotReadyError):
        asyncio.run(memory.write(ACCESS, round_input()))


def test_conflicting_concurrent_writes_have_one_winner(setup):
    memory, engine, _ = setup
    first = round_input()
    second = replace(first, materials=(message("u1", "user", "周六答辩"),))

    async def run():
        return await asyncio.gather(memory.write(ACCESS, first), memory.write(ACCESS, second), return_exceptions=True)

    results = asyncio.run(run())
    assert sum(isinstance(r, MemoryConflictError) for r in results) == 1
    assert sum(not isinstance(r, Exception) for r in results) == 1
    assert len(records(engine, acceptances)) == 1
    assert memory._store._vector_index.collection.count() == len(records(engine, contents))


def test_schema_initialization_rejects_legacy_tables_without_changing_them(tmp_path):
    from sqlalchemy import inspect, text

    engine = create_engine(f"sqlite:///{tmp_path / 'old.sqlite'}")
    try:
        with engine.begin() as db:
            db.execute(text("CREATE TABLE agent_memory_records (id TEXT PRIMARY KEY, content TEXT)"))
            db.execute(text("INSERT INTO agent_memory_records VALUES ('old', 'keep')"))
        with pytest.raises(RuntimeError, match="explicit migration"):
            initialize_schema(engine)
        assert inspect(engine).get_table_names() == ["agent_memory_records"]
        with engine.connect() as db:
            assert db.execute(text("SELECT content FROM agent_memory_records")).scalar_one() == "keep"
    finally:
        engine.dispose()


def test_retry_in_fresh_process_uses_persistent_sql_and_chroma(setup, tmp_path):
    import json
    import os
    import subprocess
    import sys

    from src.agent.memory._input import canonical_json

    memory, engine, _ = setup
    first = asyncio.run(memory.write(ACCESS, round_input()))
    input_path = tmp_path / "input.json"
    input_path.write_text(canonical_json(round_input()), encoding="utf-8")
    script = """
import asyncio, json, sys
from datetime import datetime
from pathlib import Path
from sqlalchemy import create_engine
from src.agent.memory import Memory, MemorySearchConfig
from src.agent.memory.contracts import MemoryAccess, MemoryInput, MemorySourceRef, TextMemoryMaterial, MemoryQuery
from src.infrastructure.persistence.memory.chroma_index import ChromaMemoryIndex, IndexConfig
from src.infrastructure.models.embedding.module import EmbeddingModule
from src.infrastructure.persistence.memory.store import MemoryStore
class NoEmbeddingCalls:
    model = "test-model"
    async def aembed_documents(self, texts):
        raise AssertionError("ready retry must reuse persisted vectors")
root = Path(sys.argv[1])
data = json.loads((root / "input.json").read_text(encoding="utf-8"))
data["source_ref"] = MemorySourceRef(**data["source_ref"])
data["occurred_at"] = datetime.fromisoformat(data["occurred_at"])
materials = []
for item in data["materials"]:
    item["source_ref"] = MemorySourceRef(**item["source_ref"])
    item["occurred_at"] = datetime.fromisoformat(item["occurred_at"])
    materials.append(TextMemoryMaterial(**item))
data["materials"] = tuple(materials)
engine = create_engine("sqlite:///" + str(root / "memory.sqlite"))
index = ChromaMemoryIndex(root / "index", IndexConfig("test-model", 2, "test-memory"))
store = MemoryStore(engine=engine, embeddings=EmbeddingModule("MemoryStore", NoEmbeddingCalls()), vector_index=index)
memory = Memory(store=store, character_ids=frozenset({"luotianyi"}),
                search_config=MemorySearchConfig(count_tokens=len))
result = asyncio.run(memory.write(MemoryAccess("luotianyi", "user-1"), MemoryInput(**data)))
found = asyncio.run(memory.search(MemoryAccess("luotianyi", "user-1"),
    MemoryQuery("", data["occurred_at"], "Asia/Shanghai", ("user",), object_ref=result.object_ref),
    max_candidates=2, association="none"))
assert [m.text for item in found.items for m in item.materials] == ["周五答辩", "帮我检查讲稿", "好", "到时候一起检查"]
print(json.dumps({"status": result.status, "object": result.object_ref.node_id,
                  "contents": result.memory_ids, "vectors": index.collection.count()}))
engine.dispose()
"""
    env = dict(os.environ, PYTHONPATH=str(Path(__file__).resolve().parents[3]))
    completed = subprocess.run(
        [sys.executable, "-c", script, str(tmp_path)],
        env=env,
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=45,
    )
    assert completed.returncode == 0, completed.stderr
    result = json.loads(completed.stdout.strip().splitlines()[-1])
    assert result == {
        "status": "unchanged",
        "object": first.object_ref.node_id,
        "contents": list(first.memory_ids),
        "vectors": 2,
    }


@pytest.mark.parametrize("failure", ["embedding", "vector_before", "vector_partial", "sql_finish", "cancel"])
def test_store_write_owns_cross_storage_failure_and_retry(setup, monkeypatch, failure):
    """直接调用统一存储入口，证明恢复不依赖 Memory 的写入编排。"""
    from sqlalchemy import event
    from src.agent.memory._prepare import prepare

    memory, engine, embedder = setup
    store = memory._store
    batch = prepare(round_input())
    original = store._vector_index.upsert

    def fail_vector(rows, vectors, nodes):
        if failure == "vector_partial":
            original(rows[:1], vectors[:1], nodes)
        raise RuntimeError("vector failure")

    def fail_sql(conn, cursor, statement, parameters, context, executemany):
        if statement.startswith("UPDATE agent_memory_records"):
            raise RuntimeError("SQL completion failure")

    expected_error = asyncio.CancelledError if failure == "cancel" else RuntimeError
    with monkeypatch.context() as patch:
        if failure in ("embedding", "cancel"):
            embedder.failure = expected_error("embedding interrupted")
        if failure.startswith("vector"):
            patch.setattr(store._vector_index, "upsert", fail_vector)
        if failure == "sql_finish":
            event.listen(engine, "before_cursor_execute", fail_sql)
        try:
            with pytest.raises(expected_error):
                asyncio.run(store.write(batch))
        finally:
            if failure == "sql_finish":
                event.remove(engine, "before_cursor_execute", fail_sql)
            embedder.failure = None

    assert len(records(engine, acceptances)) == 1
    assert len(records(engine, contents)) == 2
    assert all(n["index_state"] == "pending" for n in records(engine, contents))
    expected_count = {"vector_partial": 1, "sql_finish": 2}.get(failure, 0)
    assert store._vector_index.collection.count() == expected_count
    ids = {row["id"] for row in records(engine, fragments)}
    recovered = MemoryStore(
        engine=engine, embeddings=EmbeddingModule("MemoryStore", embedder), vector_index=store._vector_index
    )
    result = asyncio.run(recovered.write(batch))
    assert result.created is False
    assert result.object_id == batch.obj["id"]
    assert result.content_ids == tuple(n["id"] for n in batch.nodes)
    assert all(n["index_state"] == "ready" for n in records(engine, contents))
    assert set(store._vector_index.collection.get()["ids"]) == ids
    calls = len(embedder.calls)
    assert asyncio.run(recovered.write(batch)) == result
    assert len(embedder.calls) == calls


def test_store_write_reports_conflict_without_memory_wrapper(setup):
    from src.agent.memory._prepare import prepare
    from src.infrastructure.persistence.memory.errors import AcceptanceConflict

    memory, engine, embedder = setup
    store = memory._store
    original = asyncio.run(store.write(prepare(round_input())))
    changed = replace(round_input(), materials=(message("u1", "user", "周六答辩"),))
    with pytest.raises(AcceptanceConflict):
        asyncio.run(store.write(prepare(changed)))
    assert len(embedder.calls) == 1
    assert len(records(engine, acceptances)) == 1
    assert asyncio.run(store.write(prepare(round_input()))).content_ids == original.content_ids


@pytest.mark.asyncio
async def test_registered_embedding_module_writes_persistent_memory(setup, monkeypatch):
    """经服务注册并走现有 HTTP 适配器，生成的向量写入真实持久索引。"""
    import json

    import httpx
    from src.infrastructure.models.service import LLMService

    memory, engine, _ = setup
    requests = []

    def respond(request):
        payload = json.loads(request.content)
        requests.append(payload)
        return httpx.Response(
            200, json={"data": [{"index": i, "embedding": [3.0, 4.0]} for i in range(len(payload["input"]))]}
        )

    client = httpx.AsyncClient
    monkeypatch.setattr(httpx, "AsyncClient", lambda **kwargs: client(**kwargs, transport=httpx.MockTransport(respond)))
    service = LLMService(
        {
            "available_embeddings": {
                "memory": {
                    "api_type": "siliconflow",
                    "model": "test-model",
                    "api_key": "test-key",
                    "base_url": "https://embedding.invalid/v1",
                }
            }
        }
    )
    module = service.register_embedding_module("MemoryStore", {"embedding": {"name": "memory"}})
    store = MemoryStore(engine=engine, embeddings=module, vector_index=memory._store._vector_index)
    caller = Memory(store=store, character_ids=frozenset({"luotianyi"}))
    first = await caller.write(ACCESS, round_input())
    assert (await caller.write(ACCESS, round_input())).memory_ids == first.memory_ids
    assert len(requests) == 1
    assert requests[0]["model"] == "test-model"
    assert len(requests[0]["input"]) == 2
    assert store._vector_index.collection.count() == 2
    with pytest.raises(ValueError, match="已注册"):
        service.register_embedding_module("MemoryStore", {"embedding": {"name": "memory"}})
    with pytest.raises(ValueError, match="未找到"):
        service.register_embedding_module("Missing", {"embedding": {"name": "absent"}})


def test_embedding_model_mismatch_rejected_before_storage(setup):
    """实际模型与持久清单不一致时，不允许打开写入入口。"""
    memory, engine, embedder = setup
    embedder.model = "different-model"
    with pytest.raises(IndexConfigurationConflict, match="embedding model"):
        MemoryStore(
            engine=engine, embeddings=EmbeddingModule("MemoryStore", embedder), vector_index=memory._store._vector_index
        )
    assert embedder.calls == []


@pytest.mark.parametrize("config", [{"api_type": "unknown", "model": "test"}, {"api_key": "test"}])
def test_invalid_embedding_service_config_fails(config):
    """错误模型配置必须阻止服务初始化，不能悄悄跳过。"""
    from src.infrastructure.models.service import LLMService

    with pytest.raises(ValueError):
        LLMService({"available_embeddings": {"memory": config}})


def song_input(*, lyrics="枫叶飘过春风", song_id="song-1"):
    return MemoryInput(
        "song",
        None,
        "luotianyi",
        None,
        "public",
        NOW,
        (
            SongMemoryMaterial(
                song_id, "纸飞机", ("折纸之歌",), "ilem 的曲目", lyrics, "上传甲", ("洛天依",), ("春风",)
            ),
        ),
        None,
        None,
    )


@pytest.fixture
def songs_backend(tmp_path, request):
    engine = create_engine(f"sqlite:///{tmp_path / 'memory.sqlite'}")
    initialize_schema(engine)
    if getattr(request, "param", None) == "legacy":
        seed_legacy_songs(tmp_path / "songs.sqlite")
    song_db = open_song_database({"db_folder": str(tmp_path), "db_file": "songs.sqlite"})
    embedder = Embeddings()
    config = replace(CONFIG, chunker_version=SONG_WINDOWS)
    index = initialize_index(tmp_path / "index", config)
    store = MemoryStore(
        engine=engine, embeddings=EmbeddingModule("song-test", embedder), vector_index=index, songs=SongRows(song_db)
    )
    memory = Memory(store=store, character_ids=frozenset({"luotianyi", "other"}), search_config=MemorySearchConfig(len))
    yield memory, engine, embedder, song_db
    song_db.dispose()
    engine.dispose()


def seed_legacy_songs(path):
    material = song_input(song_id="legacy-target").materials[0]
    with closing(sqlite3.connect(path)) as db, db:
        db.execute(
            "CREATE TABLE songs (uuid VARCHAR PRIMARY KEY, name VARCHAR NOT NULL, safe_name VARCHAR NOT NULL, "
            "uploader VARCHAR, singers VARCHAR, introduction TEXT NOT NULL, lyrics TEXT NOT NULL)"
        )
        db.executemany(
            "INSERT INTO songs VALUES (?, ?, ?, ?, ?, ?, ?)",
            [
                (
                    uuid,
                    material.name,
                    material.name,
                    material.uploader,
                    ",".join(material.singers),
                    intro,
                    material.lyrics,
                )
                for uuid, intro in (("legacy-other", "同名的另一首歌"), (material.song_id, material.introduction))
            ],
        )
        db.execute("PRAGMA user_version=1")
    migrate_song_database(path)


@pytest.mark.parametrize("songs_backend", ["legacy"], indirect=True)
async def test_legacy_song_is_accepted_by_exact_uuid(songs_backend):
    memory, engine, _, song_db = songs_backend
    value = song_input(song_id="legacy-target")
    material = value.materials[0]

    invalid = replace(value, materials=(replace(material, introduction="不同的简介"),))
    with pytest.raises(MemoryConflictError):
        await memory.write(ACCESS, invalid)
    first = await memory.write(ACCESS, value)
    assert first.status == "created"
    assert await memory.write(ACCESS, value) == replace(first, status="unchanged")
    with pytest.raises(MemoryConflictError):
        await memory.write(ACCESS, invalid)

    query = MemoryQuery("", NOW, "UTC", ("public",), song_id="legacy-target")
    hits = await memory.search(ACCESS, query, max_candidates=1)
    assert hits.items[0].object.ref == first.object_ref
    assert records(engine, objects)[0]["source_record_id"] == "legacy-target"
    with Session(song_db) as session:
        assert session.query(Song).count() == 2
        assert session.get(Song, "legacy-target").index_state == "ready"
        assert session.get(Song, "legacy-other").introduction == "同名的另一首歌"
        assert session.get(Song, "legacy-other").input_hash is None


async def test_song_pending_before_memory_object_and_retry_is_idempotent(songs_backend, monkeypatch):
    memory, engine, embedder, song_db = songs_backend
    value = song_input(lyrics="春风吹过枫树林" * 100)
    accept = memory._store._sql.accept

    def fail(*args):
        raise OSError("正本投影不可写")

    with monkeypatch.context() as patch:
        patch.setattr(memory._store._sql, "accept", fail)
        with pytest.raises(OSError, match="正本投影不可写"):
            await memory.write(ACCESS, value)
    assert records(engine, objects) == []
    with Session(song_db) as session:
        assert session.get(Song, "song-1").index_state == "pending"
    for query in (
        MemoryQuery("", NOW, "UTC", ("public",), song_id="song-1"),
        MemoryQuery("枫树林", NOW, "UTC", ("public",), kinds=("song",)),
    ):
        with pytest.raises(MemoryIndexNotReadyError):
            await memory.search(ACCESS, query, max_candidates=1)
    assert memory._store._sql.accept == accept

    embedder.failure = RuntimeError("嵌入中断")
    with pytest.raises(RuntimeError, match="嵌入中断"):
        await memory.write(ACCESS, value)
    with pytest.raises(MemoryIndexNotReadyError):
        await memory.search(ACCESS, query, max_candidates=1)
    embedder.failure = None
    first, repeated = await asyncio.gather(
        memory.write(ACCESS, value),
        memory.write(MemoryAccess("other", "user-2"), replace(value, owner_character_id="other", occurred_at=None)),
    )
    assert first == repeated
    assert first.status == "unchanged"
    assert len(embedder.calls) == 2
    with Session(song_db) as session:
        assert session.get(Song, "song-1").index_state == "ready"
    with pytest.raises(MemoryConflictError):
        await memory.write(ACCESS, song_input(lyrics="冲突正文"))
    assert len(records(engine, acceptances)) == 1
    assert len(records(engine, contents)) == 3
    assert len(records(engine, fragments)) > 3


@pytest.mark.parametrize("window", ["before_memory_object", "after_vectors"])
async def test_offline_rebuild_completes_pending_song_in_both_crash_windows(songs_backend, monkeypatch, window):
    memory, engine, embedder, song_db = songs_backend
    lyrics = "月影落在银河尽头" * 60
    value = song_input(lyrics=lyrics)
    store = memory._store

    def crash(*args):
        raise OSError("模拟写入中断")

    with monkeypatch.context() as patch:
        if window == "before_memory_object":
            patch.setattr(store._sql, "accept", crash)
        else:
            patch.setattr(store._songs, "mark_ready", crash)
        with pytest.raises(OSError, match="模拟写入中断"):
            await memory.write(ACCESS, value)
    if window == "before_memory_object":
        assert not records(engine, objects)
    else:
        nodes = records(engine, contents)
        assert len(nodes) == 3 and all(node["index_state"] == "ready" for node in nodes)
        await store.verify_contents({node["id"] for node in nodes})

    with Session(song_db) as session:
        row = session.get(Song, "song-1")
        assert row.index_state == "pending"
        assert row.lyrics == lyrics

    exact = MemoryQuery("", NOW, "UTC", ("public",), song_id="song-1")
    with pytest.raises(MemoryIndexNotReadyError):
        await memory.search(ACCESS, exact, max_candidates=1)
    index = store._vector_index
    songs = SongRows(song_db)
    assert (
        await rebuild_index(
            engine=engine,
            directory=index.directory,
            config=index.config,
            embeddings=embedder,
            offline=True,
            songs=songs,
        )
        == 3
    )
    rebuilt = ChromaMemoryIndex(index.directory, index.config)
    memory = Memory(
        store=MemoryStore(engine=engine, embeddings=embedder, vector_index=rebuilt, songs=songs),
        character_ids=frozenset({"luotianyi"}),
        search_config=MemorySearchConfig(len),
    )
    result = await memory.search(ACCESS, exact, max_candidates=1)
    assert result.items[0].content_kind == "introduction"
    matches = await memory.search(
        ACCESS,
        MemoryQuery("月影落在银河尽头", NOW, "UTC", ("public",), kinds=("song",)),
        max_candidates=1,
        association="none",
    )
    assert matches.items[0].materials[0].text == lyrics
    assert matches.items[0].object.ref == result.items[0].object.ref
    assert all(row["term_counts"] for row in records(engine, fragments))
    with Session(song_db) as session:
        assert session.get(Song, "song-1").index_state == "ready"
    assert (await memory.write(ACCESS, value)).status == "unchanged"


async def test_song_occurrence_filters_by_first_accepted_timestamp(songs_backend):
    memory, _, _, song_db = songs_backend
    first = NOW.replace(hour=23)
    retry = first + timedelta(days=1)
    initial = await memory.write(ACCESS, replace(song_input(), occurred_at=first))
    assert await memory.write(ACCESS, replace(song_input(), occurred_at=retry)) == replace(initial, status="unchanged")
    exact = MemoryQuery(
        "",
        retry,
        "Asia/Shanghai",
        ("public",),
        song_id="song-1",
        date_from=date(2026, 12, 4),
        date_to=date(2026, 12, 4),
    )
    selected = await memory.search(ACCESS, exact, max_candidates=1)
    result = selected.items[0]
    assert result.object.occurred_at == first
    assert result.materials[0].occurred_at == first
    later = date(2026, 12, 5)
    with pytest.raises(PermissionError):
        await memory.search(ACCESS, replace(exact, date_from=later, date_to=later), max_candidates=1)
    with Session(song_db) as session:
        assert session.get(Song, "song-1").occurred_at == first.isoformat()


def walk_material(key, text, when=NOW, role="observation"):
    return TextMemoryMaterial(MemorySourceRef("citywalk_material", key), None, None, text, when, role)


def citywalk_input(event, report, *materials, when=NOW):
    return MemoryInput(
        "citywalk",
        MemorySourceRef("citywalk_report", report),
        ACCESS.character_id,
        None,
        "character_private",
        when,
        materials,
        event,
        None,
    )


async def test_citywalk_report_retry_reuses_each_material_without_creating_a_summary(setup):
    memory, engine, embedder = setup
    first_stop = walk_material("flower", "在花店买了桂花")
    second_stop = walk_material("book", "在书店买了绘本")
    first = citywalk_input("walk", "r1", first_stop, second_stop)
    initial = await memory.write(ACCESS, first)
    retry = await memory.write(ACCESS, first)
    assert retry.status == "unchanged"
    assert retry.memory_ids == initial.memory_ids
    assert len(set(initial.memory_ids)) == 2
    third_stop = walk_material("tea", "在茶馆喝了茉莉花茶")
    added = await memory.write(ACCESS, citywalk_input("walk", "r2", second_stop, third_stop))
    assert added.object_ref == initial.object_ref
    assert added.memory_ids[0] == initial.memory_ids[1]
    assert embedder.calls == [[first_stop.text, second_stop.text], [third_stop.text]]
    assert [row["source_namespace"] for row in records(engine, objects)] == ["citywalk_event"]
    assert {row["source_namespace"] for row in records(engine, acceptances)} == {"citywalk_report"}
    assert {row["content_kind"] for row in records(engine, contents)} == {"observation"}
    with pytest.raises(MemoryConflictError):
        await memory.write(ACCESS, replace(first, materials=(third_stop,)))


async def test_citywalk_conflicting_summary_rolls_back_report_and_new_observation(setup):
    memory, engine, embedder = setup
    summary = walk_material("summary", "散步很开心", role="summary")
    await memory.write(ACCESS, citywalk_input("walk", "r1", summary))
    new_stop = walk_material("flower", "参观了花店")
    different = walk_material("new-summary", "下雨提前结束", role="summary")
    with pytest.raises(MemoryConflictError):
        await memory.write(ACCESS, citywalk_input("walk", "r2", new_stop, different, when=NOW - timedelta(days=1)))
    assert [row["source_record_id"] for row in records(engine, acceptances)] == ["r1"]
    assert [row["content"] for row in records(engine, contents)] == [summary.text]
    assert records(engine, objects)[0]["occurred_at"] == NOW.isoformat()
    reused = await memory.write(ACCESS, citywalk_input("walk", "r2", new_stop, summary))
    assert reused.status == "created"
    assert embedder.calls[-1] == [new_stop.text]


async def test_citywalk_reused_pending_material_can_be_indexed_then_original_report_retried(setup):
    memory, _, embedder = setup
    shared = walk_material("shared", "在花店选了桂花")
    other = walk_material("other", "在河边看风景")
    original = citywalk_input("walk", "r1", shared, other)
    embedder.failure = RuntimeError("嵌入暂时不可用")
    with pytest.raises(RuntimeError, match="嵌入暂时不可用"):
        await memory.write(ACCESS, original)
    embedder.failure = None
    extra = walk_material("extra", "在咖啡馆休息")
    saved = await memory.write(ACCESS, citywalk_input("walk", "r2", shared, extra))
    retry = await memory.write(ACCESS, original)
    assert retry.status == "unchanged"
    assert retry.object_ref == saved.object_ref and retry.memory_ids[0] == saved.memory_ids[0]
    assert embedder.calls == [[shared.text, other.text], [shared.text, extra.text], [other.text]]


def dynamic_input(identifier, text, *, post=None, parent=None, user="user-1", speaker="user", when=NOW):
    kind = "dynamic_post" if post is None else "dynamic_comment"
    link = None
    if post is not None:
        root = MemorySourceRef("dynamic_post", post)
        link = DynamicReplyInput(root, MemorySourceRef("dynamic_comment", parent) if parent else root)
    return MemoryInput(
        kind=kind,
        source_ref=None,
        owner_character_id="luotianyi",
        subject_user_id=user if link else None,
        visibility="user_character_private" if link else "public",
        occurred_at=when,
        materials=(
            TextMemoryMaterial(
                MemorySourceRef(kind, identifier),
                speaker,
                "luotianyi" if speaker == "character" else user,
                text,
                when,
                None,
            ),
        ),
        event_id=None,
        dynamic_link=link,
    )


@pytest.mark.asyncio
async def test_dynamic_write_resolves_formal_sources_and_rolls_back_invalid_relationships(setup):
    memory, engine, embeddings = setup
    root = dynamic_input("root", "原帖")
    another = dynamic_input("another", "其他线程")
    parent = dynamic_input("parent", "直接评论", post="root")
    reply = dynamic_input(
        "reply", "角色的直接回复", post="root", parent="parent", speaker="character", when=NOW + timedelta(seconds=1)
    )
    with pytest.raises(MemoryConflictError):
        await memory.write(ACCESS, parent)
    assert not records(engine, objects)
    assert not embeddings.calls

    for value in (root, another, parent, reply):
        await memory.write(ACCESS, value)
    rows = records(engine, contents)
    by_text = {row["content"]: row for row in rows}
    assert by_text["直接评论"]["reply_to_content_id"] == by_text["原帖"]["id"]
    node = by_text["角色的直接回复"]
    assert node["reply_to_content_id"] == by_text["直接评论"]["id"]
    assert node["object_id"] == by_text["原帖"]["object_id"]
    assert node["material_map"][0]["speaker_id"] == "luotianyi"
    thread = next(row for row in records(engine, objects) if row["id"] == node["object_id"])
    assert (thread["kind"], thread["source_record_id"], thread["visibility"], thread["occurred_at"]) == (
        "dynamic_thread",
        "root",
        "public",
        NOW.isoformat(),
    )
    assert (await memory.write(ACCESS, reply)).status == "unchanged"
    for invalid in (
        dynamic_input("a", "同线程缺父", post="root", parent="missing"),
        dynamic_input("b", "跨线程", post="another", parent="parent"),
        dynamic_input("self", "自环", post="root", parent="self"),
        dynamic_input("reply", "重复来源换父", post="root"),
        dynamic_input("parent", "循环", post="root", parent="reply"),
        dynamic_input("parent", "重复来源换所有人", post="root", user="user-2"),
    ):
        with pytest.raises(MemoryConflictError):
            await memory.write(MemoryAccess(ACCESS.character_id, invalid.subject_user_id), invalid)
    assert records(engine, contents) == rows
    assert len(records(engine, acceptances)) == len(rows) == len(records(engine, fragments)) == 4


@pytest.mark.asyncio
async def test_concurrent_dynamic_retries_keep_one_root_and_one_reply(setup):
    memory, engine, embeddings = setup
    reopened = build(engine, embeddings)
    for value in (dynamic_input("p", "正式原帖"), dynamic_input("c", "用户评论", post="p")):
        first, second = await asyncio.gather(memory.write(ACCESS, value), reopened.write(ACCESS, value))
        assert {first.status, second.status} == {"created", "unchanged"}
        assert first.memory_ids == second.memory_ids
    assert len(records(engine, objects)) == 1
    assert {row["content_kind"] for row in records(engine, contents)} == {"post", "comment"}


def test_long_chat_turn_reopens_with_overlap_and_original_text(tmp_path):
    engine = create_engine(f"sqlite:///{tmp_path / 'memory.sqlite'}")
    initialize_schema(engine)
    config = replace(CONFIG, chunker_version=TURN_WINDOWS)
    initialize_index(tmp_path / "index", config)
    value = round_input()
    long_text = "答辩" * 1024 + "最后一句"
    value = replace(value, materials=(*value.materials[:2], replace(value.materials[2], text=long_text)))
    asyncio.run(build(engine, Embeddings(), config).write(ACCESS, value))
    reopened = build(engine, Embeddings(), config)
    assert asyncio.run(reopened.write(ACCESS, value)).status != "created"
    node = next(n for n in records(engine, contents) if n["content_kind"] == "character_turn")
    assert node["content"] == long_text
    parts = sorted(
        (r for r in records(engine, fragments) if r["content_id"] == node["id"]), key=lambda r: r["position"]
    )
    assert [p["chunk_text"] for p in parts] == [long_text[:2048], long_text[1920:]]
    engine.dispose()
