"""停用新记忆读写后显式重建投影；正本身份和关系始终保留。"""

import asyncio
import json
from pathlib import Path

from sqlalchemy import Engine, delete, func, select, update

from src.infrastructure.models.embedding.module import EmbeddingModule
from src.infrastructure.persistence.song_knowledge import SongRows

from ._projection import TOKENIZER_VERSION, lexical_rows
from ._sql import SqlMemoryStore
from .batches import song_batch
from .chroma_index import ChromaMemoryIndex, IndexConfig, _client, initialize_index
from .chunking import CHUNKER_VERSIONS, fragment_row, split_content
from .errors import IndexConfigurationConflict
from .schema import check_schema, chunks, contents, enable_foreign_keys
from .store import MemoryStore


def pending_counts(engine: Engine) -> dict[str, int]:
    """只读 SQL 状态，允许在运行中的实例上观察尚未完成的写入。"""
    check_schema(engine)
    with engine.connect() as db:
        db.exec_driver_sql("BEGIN")
        return _pending(db)


def _pending(db):
    return {
        table.name: db.scalar(select(func.count()).select_from(table).where(table.c.index_state == "pending"))
        for table in (contents, chunks)
    }


def verify_index(
    *, engine: Engine, directory: Path, config: IndexConfig, offline: bool, sample_size: int | None = None
) -> int:
    """停机后从正本重算片段与词频，核对向量记录覆盖和元数据，不调用模型。"""
    if offline is not True:
        raise ValueError("stop all memory readers and writers before verification")
    if config.tokenizer_version != TOKENIZER_VERSION or config.chunker_version not in CHUNKER_VERSIONS:
        raise IndexConfigurationConflict("unsupported tokenizer or chunker")
    if sample_size is not None and sample_size <= 0:
        raise ValueError("sample size must be positive")
    SqlMemoryStore(engine, config.config_hash)
    index = ChromaMemoryIndex(directory, config)
    with engine.connect() as db:
        db.exec_driver_sql("BEGIN")
        total = db.scalar(select(func.count()).select_from(chunks))
        if sample_size is not None and any(_pending(db).values()):
            raise IndexConfigurationConflict("content index pending or inconsistent")
        statement = select(contents)
        if sample_size is not None:
            sample = select(contents.c.id).order_by(func.random()).limit(sample_size)
            statement = statement.where(contents.c.id.in_(sample))
        checked = covered = 0
        for batch in db.execute(statement).mappings().partitions(300):
            nodes = [dict(row) for row in batch]
            covered += _check_batch(db, index, nodes, config)
            checked += len(nodes)
        if sample_size is None and covered != total:
            raise IndexConfigurationConflict("unexpected SQL projection")
        if index.collection.count() != total:
            raise IndexConfigurationConflict("unexpected Chroma projection")
        return checked


def _check_batch(db, index, nodes, config):
    rows = db.execute(select(chunks).where(chunks.c.content_id.in_([n["id"] for n in nodes])))
    saved = {row["id"]: dict(row) for row in rows.mappings()}
    projections = list(saved.values())
    for node in nodes:
        if node["index_state"] != "ready" or node["index_config_hash"] != config.config_hash:
            raise IndexConfigurationConflict("content index pending or inconsistent")
        for fragment in split_content(node, config.chunker_version):
            expected = fragment_row(fragment, config.config_hash)
            expected.update(lexical_rows([expected])[0])
            expected["index_state"] = "ready"
            if saved.pop(expected["id"], None) != expected:
                raise IndexConfigurationConflict("SQL projection missing or inconsistent")
    if saved:
        raise IndexConfigurationConflict("unexpected SQL projection")
    index.verify(projections, nodes)
    return len(projections)


def reset_sql(engine: Engine, config: IndexConfig) -> list[dict]:
    """先原子标记所有内容待索引，再重建派生片段；失败不得留下 ready 假象。"""
    enable_foreign_keys(engine)
    check_schema(engine)
    if config.chunker_version not in CHUNKER_VERSIONS:
        raise ValueError("unsupported rebuild chunker")
    with engine.begin() as db:
        nodes = [dict(row) for row in db.execute(select(contents)).mappings()]
        db.execute(update(contents).values(index_state="pending", index_config_hash=None))
        db.execute(delete(chunks))
        rows = [
            fragment_row(fragment, config.config_hash)
            for node in nodes
            for fragment in split_content(node, config.chunker_version)
        ]
        if rows:
            db.execute(chunks.insert(), rows)
    return nodes


def reset_vector(directory: Path, config: IndexConfig) -> None:
    """只删除显式索引目录清单指定的旧集合，再初始化目标集合。"""
    path = directory / "index.json"
    client = _client(directory)
    old = json.loads(path.read_text(encoding="utf-8")) if path.exists() else None
    names = {config.vector_collection}
    if old:
        names.add(old["vector_collection"])
    existing = {c.name for c in client.list_collections()}
    for name in names & existing:
        client.delete_collection(name)
    if path.exists():
        path.unlink()
    initialize_index(directory, config)


async def rebuild_index(
    *,
    engine: Engine,
    directory: Path,
    config: IndexConfig,
    embeddings: EmbeddingModule,
    offline: bool,
    songs: SongRows | None = None,
) -> int:
    """运维先停用该索引读写，再传 offline=True；返回重建的内容数。

    此入口允许恢复缺失向量及失败批次，也支持显式更换嵌入配置。
    不提供在线并发重建。失败保留 pending 状态，重新执行本入口可恢复。
    """
    if offline is not True:
        raise ValueError("stop all memory readers and writers before rebuilding")
    if embeddings.model != config.embedding_model:
        raise ValueError("rebuild embedding model mismatch")
    pending = await asyncio.to_thread(songs.pending_songs) if songs is not None else ()
    batches = [song_batch(song, config.chunker_version) for song in pending]
    nodes = await asyncio.to_thread(reset_sql, engine, config)
    await asyncio.to_thread(reset_vector, directory, config)
    index = initialize_index(directory, config)
    store = MemoryStore(engine=engine, embeddings=embeddings, vector_index=index, songs=songs)
    snapshot = await store.snapshot()
    pending_ids = {batch.acceptance["id"] for batch in batches}
    for acceptance_id in sorted({n["acceptance_id"] for n in nodes} - pending_ids):
        accepted = [n for n in snapshot.contents if n["acceptance_id"] == acceptance_id]
        ids = {n["id"] for n in accepted}
        fragments = [r for r in snapshot.chunks if r["content_id"] in ids]
        await store._index(accepted, fragments)
    for batch in batches:
        await store._index_song_batch(batch)
    rebuilt_ids = {n["id"] for n in nodes}
    rebuilt_ids.update(n["id"] for batch in batches for n in batch.nodes)
    return len(rebuilt_ids)
