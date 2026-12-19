"""启动时区分新记忆实例和已有但不匹配的索引。"""

import json
from types import SimpleNamespace

import pytest
from sqlalchemy import text

from src.agent_runtime.chat_memory import build_chat_memory, open_chat_memory_store
from src.infrastructure.persistence.database.database_service import DatabaseManager
from src.infrastructure.persistence.database.sql_database import Conversation, User
from src.infrastructure.persistence.memory.errors import IndexConfigurationConflict
from tests.integration.persistence.test_memory_v1_write import Embeddings


@pytest.mark.parametrize("history", ["conversation", "citywalk_report"])
def test_runtime_memory_refuses_empty_directories_for_the_same_existing_business_db(tmp_path, history):
    database = DatabaseManager({"sql_db_folder": str(tmp_path), "sql_db_file": "business.sqlite"})
    aliases = tmp_path / "aliases.json"
    aliases.write_text("[]", encoding="utf-8")
    llm_service = SimpleNamespace(
        register_embedding_module=lambda *_: Embeddings(), register_rerank_module=lambda *_: None
    )

    def start_memory(directory):
        return build_chat_memory(
            {
                "index_directory": str(directory),
                "index": {"dimensions": 2, "vector_collection": "chat-memory-v1"},
                "public_aliases_file": str(aliases),
                "song_database": {"db_folder": str(tmp_path), "db_file": "songs.sqlite"},
                "search": {},
                "max_candidates": 10,
            },
            llm_service=llm_service,
            database=database,
            character_ids=frozenset({"luotianyi"}),
        )

    original = tmp_path / "original"
    start_memory(original)
    assert (original / "memory.sqlite").is_file()
    with database.open_sql_session() as session:
        if history == "citywalk_report":
            session.execute(
                text(
                    "CREATE TABLE citywalk_reports (report_id TEXT PRIMARY KEY, event_id TEXT NOT NULL, "
                    "character_id TEXT NOT NULL, summary TEXT NOT NULL, created_at TEXT NOT NULL)"
                )
            )
            session.execute(
                text(
                    "INSERT INTO citywalk_reports VALUES "
                    "('report-1', 'walk-1', 'luotianyi', :summary, '2026-12-11T00:00:00Z')"
                ),
                {"summary": "在河边看见白鹭"},
            )
        else:
            session.add(User(uuid="owner", username="owner", password="hash"))
            session.add(
                Conversation(user_id="owner", character_id="luotianyi", source="user", type="text", content="历史")
            )
        session.commit()

    empty = tmp_path / "empty"
    empty.mkdir()
    missing = tmp_path / "missing"
    message = r"业务库已有历史数据.*index_directory.*migrate_memory_v1\.py"
    for directory in (empty, missing):
        with pytest.raises(IndexConfigurationConflict, match=message):
            start_memory(directory)
    assert list(empty.iterdir()) == []
    assert not missing.exists()
    start_memory(original)


def test_new_memory_directory_initializes_and_reopens_without_legacy_vectors(tmp_path):
    config = {
        "index_directory": str(tmp_path / "chat-memory"),
        "index": {"dimensions": 2, "vector_collection": "chat-memory-v1"},
    }
    embeddings = Embeddings()
    open_chat_memory_store(config, embeddings, create=True)
    open_chat_memory_store(config, embeddings, create=True)
    assert (tmp_path / "chat-memory/index.json").is_file()
    assert not (tmp_path / "vector_store").exists()
    assert embeddings.calls == []


@pytest.mark.parametrize("damage", ["missing_manifest", "mismatched_manifest"])
def test_existing_index_rejects_invalid_manifest(tmp_path, damage):
    config = {
        "index_directory": str(tmp_path / "chat-memory"),
        "index": {"dimensions": 2, "vector_collection": "chat-memory-v1"},
    }
    open_chat_memory_store(config, Embeddings(), create=True)
    manifest = tmp_path / "chat-memory/index.json"
    if damage == "missing_manifest":
        manifest.unlink()
    else:
        data = json.loads(manifest.read_text(encoding="utf-8"))
        manifest.write_text(json.dumps({**data, "dimensions": 20}), encoding="utf-8")
    with pytest.raises(IndexConfigurationConflict, match=r"索引清单缺失|index manifest mismatch"):
        open_chat_memory_store(config, Embeddings(), create=True)
    assert manifest.exists() is (damage != "missing_manifest")


def test_existing_memory_cannot_be_published_if_background_vector_warmup_fails(tmp_path, monkeypatch):
    from src.infrastructure.persistence.memory.chroma_index import ChromaMemoryIndex

    config = {
        "index_directory": str(tmp_path / "chat-memory"),
        "index": {"dimensions": 2, "vector_collection": "chat-memory-v1"},
    }
    embeddings = Embeddings()
    open_chat_memory_store(config, embeddings, create=True)

    def fail(self):
        raise OSError("vector graph unreadable")

    monkeypatch.setattr(ChromaMemoryIndex, "prewarm", fail)
    with pytest.raises(OSError, match="vector graph unreadable"):
        open_chat_memory_store(config, embeddings, create=True)
    assert embeddings.calls == []
