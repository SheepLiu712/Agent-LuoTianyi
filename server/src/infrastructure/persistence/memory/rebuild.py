"""停用新记忆读写后显式重建投影；正本身份和关系始终保留。"""

import asyncio
import json
from pathlib import Path
from uuid import NAMESPACE_URL, uuid5

from sqlalchemy import Engine, delete, select, update

from src.infrastructure.models.embedding.module import EmbeddingModule

from .chroma_index import IndexConfig, _client, initialize_index
from .schema import check_schema, chunks, contents, enable_foreign_keys
from .store import MemoryStore


def reset_sql(engine: Engine, config: IndexConfig) -> list[dict]:
    """先原子标记所有内容待索引，再重建派生片段；失败不得留下 ready 假象。"""
    enable_foreign_keys(engine)
    check_schema(engine)
    if config.chunker_version != "whole-content-v1":
        raise ValueError("unsupported rebuild chunker")
    with engine.begin() as db:
        nodes = [dict(row) for row in db.execute(select(contents)).mappings()]
        db.execute(update(contents).values(index_state="pending", index_config_hash=None))
        db.execute(delete(chunks))
        rows = [
            {
                "id": str(uuid5(NAMESPACE_URL, f"{n['id']}:{config.config_hash}:0")),
                "content_id": n["id"],
                "position": 0,
                "start_offset": 0,
                "end_offset": len(n["content"]),
                "chunk_text": n["content"],
                "term_counts": {},
                "token_count": 0,
                "index_config_hash": config.config_hash,
                "index_state": "pending",
            }
            for n in nodes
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
    *, engine: Engine, directory: Path, config: IndexConfig, embeddings: EmbeddingModule, offline: bool
) -> int:
    """运维先停用该索引读写，再传 offline=True；返回重建的内容数。

    此入口允许恢复缺失向量及失败批次，也支持显式更换嵌入配置。
    不提供在线并发重建。失败保留 pending 状态，重新执行本入口可恢复。
    """
    if offline is not True:
        raise ValueError("stop all memory readers and writers before rebuilding")
    if embeddings.model != config.embedding_model:
        raise ValueError("rebuild embedding model mismatch")
    nodes = await asyncio.to_thread(reset_sql, engine, config)
    await asyncio.to_thread(reset_vector, directory, config)
    index = initialize_index(directory, config)
    store = MemoryStore(engine=engine, embeddings=embeddings, vector_index=index)
    snapshot = await store.snapshot()
    for acceptance_id in sorted({n["acceptance_id"] for n in nodes}):
        accepted = [n for n in snapshot.contents if n["acceptance_id"] == acceptance_id]
        ids = {n["id"] for n in accepted}
        fragments = [r for r in snapshot.chunks if r["content_id"] in ids]
        await store._index(acceptance_id, accepted, fragments)
    return len(nodes)
