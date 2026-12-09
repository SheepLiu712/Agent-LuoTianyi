"""统一记忆存储入口：协调 SQL、Chroma、嵌入调用及关键词投影。"""

import asyncio
from dataclasses import replace
from weakref import WeakValueDictionary

from sqlalchemy import Engine

from src.infrastructure.models.embedding.module import EmbeddingModule
from src.infrastructure.persistence.song_knowledge import SongContentConflict, SongRows
from src.utils.logger import get_logger
from src.utils.owned_operation import complete_owned

from ._projection import TOKENIZER_VERSION, lexical_rows, normalize, normalized_vectors
from ._sql import SqlMemoryStore
from .batches import song_batch
from .bm25_index import BM25Index
from .chroma_index import ChromaMemoryIndex
from .chunking import CHUNKER_VERSIONS, fragment_row, split_content
from .errors import AcceptanceConflict, IndexConfigurationConflict
from .records import (
    ChunkRow,
    ContentRow,
    KeywordHit,
    MemorySnapshot,
    MemoryWriteBatch,
    SongRecord,
    StoredWriteResult,
    VectorHit,
)

logger = get_logger(__name__)


class MemoryStore:
    """Memory 唯一的存储依赖；完整写入成功后才返回。

    业务结构、权限及分片策略由 Memory 决定。本类管理正本事务、嵌入、向量
    写入、关键词投影及就绪状态，不决定关联范围、排名融合或回复预算。
    SQL 与 Chroma 不构成原子事务；失败保留已提交正本，由相同批次显式重试。
    连接和客户端由装配方创建并管理生命周期，本类不创建或迁移 SQL 表。
    """

    def __init__(
        self,
        *,
        engine: Engine,
        embeddings: EmbeddingModule,
        vector_index: ChromaMemoryIndex,
        songs: SongRows | None = None,
    ) -> None:
        """绑定已初始化的存储和嵌入客户端，并核对索引配置。

        Args:
            engine: 已完成四表初始化／迁移的 SQLite 引擎。
            embeddings: 支持异步 aembed_documents 的嵌入客户端。
            vector_index: 已打开并核对持久清单的 Chroma 适配器。

        Raises:
            TypeError: 嵌入客户端缺少调用方法。
            IndexConfigurationConflict: 分词／分片配置、模型或 SQL 索引配置不兼容。
            RuntimeError: SQL 结构未初始化或需要显式迁移。
        """
        config = vector_index.config
        if not callable(getattr(embeddings, "aembed_documents", None)):
            raise TypeError("embeddings must implement aembed_documents")
        if config.tokenizer_version != TOKENIZER_VERSION or config.chunker_version not in CHUNKER_VERSIONS:
            raise IndexConfigurationConflict("unsupported tokenizer or chunker")
        if embeddings.model != config.embedding_model:
            raise IndexConfigurationConflict("embedding model differs from index manifest")
        self._sql = SqlMemoryStore(engine, config.config_hash)
        self._embeddings = embeddings
        self._vector_index = vector_index
        self._config = config
        self._songs = songs
        self._song_locks = WeakValueDictionary()

    @property
    def chunker_version(self) -> str:
        return self._config.chunker_version

    @property
    def _song_rows(self) -> SongRows:
        if self._songs is None:
            raise RuntimeError("未配置歌曲正本数据库")
        return self._songs

    async def require_songs_ready(self, song_id: str | None, object_id: str | None) -> None:
        if self._songs is not None and await asyncio.to_thread(self._songs.pending, song_id, object_id):
            raise IndexConfigurationConflict("song index pending; retry the same song material")

    async def write_song(self, song: SongRecord, owner: str, occurred_at: str | None) -> StoredWriteResult:
        lock = self._song_locks.setdefault(song["uuid"], asyncio.Lock())
        async with lock:
            return await complete_owned(self._accept_and_index_song(song, owner, occurred_at))

    async def _accept_and_index_song(self, song, owner, occurred_at) -> StoredWriteResult:
        try:
            accepted, created = await asyncio.to_thread(self._song_rows.accept, song, owner, occurred_at)
        except SongContentConflict as exc:
            raise AcceptanceConflict(str(exc)) from exc
        result = await self._index_song_batch(song_batch(accepted, self.chunker_version))
        return replace(result, created=created)

    async def _index_song_batch(self, batch: MemoryWriteBatch) -> StoredWriteResult:
        result = await self._write(batch)
        await asyncio.to_thread(self._song_rows.mark_ready, batch.acceptance["source_record_id"])
        return result

    async def write(self, batch: MemoryWriteBatch) -> StoredWriteResult:
        """接纳完整批次并完成所有必要索引，或核对已完成的相同批次。

        Args:
            batch: 对象、接纳记录、非空内容和切片；上游已校验业务及访问规则。
                新内容为 pending，切片只含正文范围，不含向量和索引配置。

        Returns:
            稳定对象／内容标识及是否新建接纳记录。created=False 表示重复接纳，
            仍保证本次全部索引已完成，不表示跳过失败批次的恢复。

        Raises:
            ValueError: 批次切片或引用不完整；相同接纳不同输入由 AcceptanceConflict 表示。
            IndexConfigurationConflict: 所需索引缺失或配置不匹配。

        模型、Chroma 和 SQL 异常原样传播，不回退到单路索引；取消也不报告成功。
        Chroma 已成功但 SQL 最终提交失败时，重复写入相同片段 ID 后完成提交。
        """
        if not isinstance(batch, MemoryWriteBatch):
            raise TypeError("write requires MemoryWriteBatch")
        return await self._write(batch)

    async def _write(self, batch: MemoryWriteBatch) -> StoredWriteResult:
        try:
            fragments = self._fragment_rows(batch)
            created, nodes, fragments = await asyncio.to_thread(
                self._sql.accept, batch.obj, batch.acceptance, batch.nodes, fragments, batch.dynamic_reply
            )
            await self._ensure_index(nodes, fragments)
            return StoredWriteResult(batch.acceptance["object_id"], tuple(n["id"] for n in nodes), created)
        except (Exception, asyncio.CancelledError) as exc:
            logger.error(
                "memory storage write failed acceptance_id=%s config_hash=%s error=%s",
                batch.acceptance["id"],
                self._config.config_hash,
                type(exc).__name__,
            )
            raise

    def _fragment_rows(self, batch: MemoryWriteBatch) -> list[ChunkRow]:
        """根据配置派生稳定片段身份；验证上游切片完整性后交给 SQL。"""
        expected = []
        for node in batch.nodes:
            if (node["object_id"], node["acceptance_id"]) != (batch.acceptance["object_id"], batch.acceptance["id"]):
                raise ValueError("content does not belong to batch")
            expected.extend(split_content(node, self.chunker_version))
        if not expected or batch.fragments != expected:
            raise ValueError("fragment coverage does not match the configured chunker")
        if len({node["id"] for node in batch.nodes}) != len(batch.nodes):
            raise ValueError("duplicate content ID")
        return [fragment_row(fragment, self._config.config_hash) for fragment in expected]

    async def _ensure_index(self, nodes: list[ContentRow], fragments: list[ChunkRow]) -> None:
        ready = [node for node in nodes if node["index_state"] == "ready"]
        ready_ids = {node["id"] for node in ready}
        if ready:
            await asyncio.to_thread(
                self._vector_index.verify, [row for row in fragments if row["content_id"] in ready_ids], ready
            )
        if len(ready) != len(nodes):
            await self._index(
                [node for node in nodes if node["id"] not in ready_ids],
                [row for row in fragments if row["content_id"] not in ready_ids],
            )

    async def _index(self, nodes: list[ContentRow], fragments: list[ChunkRow]) -> None:
        """依次完成嵌入、Chroma 写入核对及 SQL 就绪提交；失败交由 write 记录。"""
        response = await self._embeddings.aembed_documents([f["chunk_text"] for f in fragments])
        vectors = normalized_vectors(fragments, response, self._config.dimensions)
        terms = lexical_rows(fragments)
        await asyncio.to_thread(self._vector_index.upsert, fragments, vectors, nodes)
        await asyncio.to_thread(self._sql.finish_index, {node["id"] for node in nodes}, terms)

    async def resume_dynamic_source(self, owner: str, namespace: str, record_id: str) -> bool:
        nodes, fragments = await asyncio.to_thread(self._sql.accepted_dynamic, owner, namespace, record_id)
        if not nodes:
            return False
        if not fragments:
            raise IndexConfigurationConflict("accepted dynamic source has no projection")
        await self._ensure_index(nodes, fragments)
        return True

    async def snapshot(self) -> MemorySnapshot:
        """读取一致正本快照供 Memory 判断权限和关联，不暴露 SQL 会话。"""
        return await asyncio.to_thread(self._sql.snapshot)

    async def recall(
        self,
        query: str,
        allowed_chunk_ids: set[str],
        vector_limit: int,
        keyword_limit: int,
    ) -> tuple[list[VectorHit], list[KeywordHit]]:
        """核验所需索引后执行双路召回；不在存储层融合名次。"""
        snapshot = await self.snapshot()
        rows = [r for r in snapshot.chunks if r["id"] in allowed_chunk_ids]
        nodes = [n for n in snapshot.contents if n["id"] in {r["content_id"] for r in rows}]
        if {r["id"] for r in rows} != allowed_chunk_ids or any(r["index_state"] != "ready" for r in rows):
            raise IndexConfigurationConflict("requested projection is not ready")
        if any(n["index_state"] != "ready" for n in nodes):
            raise IndexConfigurationConflict("requested content is not ready")
        if not rows:
            return [], []
        await asyncio.to_thread(self._vector_index.verify, rows, nodes)
        response = await self._embeddings.aembed_documents([query])
        if len(response) != 1:
            raise ValueError("query embedding response must contain exactly one vector")
        vector = normalize(response[0], self._config.dimensions)
        hits = await asyncio.to_thread(self._vector_index.query, vector, allowed_chunk_ids, vector_limit)
        ready = [r for r in snapshot.chunks if r["index_state"] == "ready"]
        lexical = BM25Index(ready).search(query, allowed_chunk_ids, keyword_limit)
        return hits, lexical

    async def verify_contents(self, content_ids: set[str]) -> None:
        """核验将交付正文的向量存在性；关联读取也不掩盖投影损坏。"""
        if not content_ids:
            return
        snapshot = await self.snapshot()
        nodes = [n for n in snapshot.contents if n["id"] in content_ids]
        rows = [r for r in snapshot.chunks if r["content_id"] in content_ids]
        if {n["id"] for n in nodes} != content_ids or {r["content_id"] for r in rows} != content_ids:
            raise IndexConfigurationConflict("content or projection missing")
        if any(n["index_state"] != "ready" for n in nodes) or any(r["index_state"] != "ready" for r in rows):
            raise IndexConfigurationConflict("content or projection pending")
        await asyncio.to_thread(self._vector_index.verify, rows, nodes)
