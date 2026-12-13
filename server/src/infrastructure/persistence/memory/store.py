"""统一记忆存储入口：协调 SQL、Chroma、嵌入调用及关键词投影。"""

import asyncio
from collections.abc import Iterable
from dataclasses import replace
from threading import Condition
from weakref import WeakValueDictionary

from sqlalchemy import Engine

from src.infrastructure.models.embedding.module import EmbeddingModule
from src.infrastructure.persistence.song_knowledge import SongContentConflict, SongRows
from src.utils.logger import get_logger
from src.utils.owned_operation import complete_owned

from . import _transfer
from ._projection import TOKENIZER_VERSION, lexical_rows, normalize, normalized_vectors
from ._sql import PinnedConnection, SqlMemoryStore
from .batches import song_batch
from .bm25_index import BM25Index
from .chroma_index import ChromaMemoryIndex
from .chunking import CHUNKER_VERSIONS, fragment_row, split_content
from .errors import AcceptanceConflict, IndexConfigurationConflict
from .records import (
    ChunkRow,
    ContentRow,
    KeywordHit,
    LexicalProjection,
    MemorySnapshot,
    MemoryWriteBatch,
    ObjectRow,
    SearchScope,
    SearchSnapshot,
    SongRecord,
    StoredWriteResult,
    VectorHit,
)

logger = get_logger(__name__)
EMBEDDING_BATCH_SIZE = 10  # 百炼 text-embedding-v4 的单次请求上限。


class MemoryStore:
    """Memory 唯一的存储依赖；完整写入成功后才返回。

    业务结构、权限及分片策略由 Memory 决定。本类管理正本事务、嵌入、向量
    写入、关键词投影及就绪状态，不决定关联范围、排名融合或回复预算。
    SQL 与 Chroma 不构成原子事务；失败保留已提交正本，由相同批次显式重试。
    连接和客户端由装配方管理，构造时从就绪片段初始化关键词索引。个人归档应用事务登记续跑身份。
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
        # 同步与写入共用一条 SQL 连接。评分登记后释放入口锁，可并行读取同一代倒排表。
        self._keyword_lock = self._sql.index_lock
        self._scores_done = Condition()
        self._scoring = 0
        self._sql.writer = PinnedConnection(engine)
        self._keywords = BM25Index([])
        self._version = self._sql.sync_keywords(self._keywords, None)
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
                self._accept, batch.obj, batch.acceptance, batch.nodes, fragments, batch.dynamic_reply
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
        ready = [row for row in fragments if row["index_state"] == "ready"]
        if ready:
            await asyncio.to_thread(self._vector_index.verify, ready, nodes)
        await self._index(nodes, (row for row in fragments if row["index_state"] != "ready"))

    async def _index(self, nodes: list[ContentRow], fragments: Iterable[ChunkRow]) -> None:
        """逐批核对向量并提交关键词进度，失败后从尚未就绪的片段继续。"""
        by_id = {node["id"]: node for node in nodes}
        for batch in _transfer.batches(fragments):
            ids = {row["content_id"] for row in batch}
            vectors = []
            for request in _transfer.batches(batch, size=EMBEDDING_BATCH_SIZE):
                response = await self._embeddings.aembed_documents([row["chunk_text"] for row in request])
                vectors.extend(normalized_vectors(request, response, self._config.dimensions))
            await asyncio.to_thread(self._vector_index.upsert, batch, vectors, [by_id[key] for key in ids])
            await asyncio.to_thread(self._finish_index, ids, lexical_rows(batch))

    def _accept(self, *args):
        with self._keyword_lock:
            return self._sql.accept(*args)

    def _wait_for_scores(self):
        # 调用方持有入口锁，等待期间新读者不能插队，已有读者可独立退出。
        with self._scores_done:
            self._scores_done.wait_for(lambda: self._scoring == 0)

    def _finish_index(self, ids: set[str], projections: list[LexicalProjection]) -> None:
        with self._keyword_lock:
            self._wait_for_scores()
            previous, self._version = self._version, None
            committed = self._sql.finish_index(ids, projections)
            self._keywords.update(committed)
            self._version = previous

    def _transfer_and_discard(self, operation, user_id, *args):
        with self._keyword_lock:
            self._wait_for_scores()
            previous, self._version = self._version, None
            self._sql.visibility.dirty_users.add(user_id)
            *result, deleted = operation(self._sql.writer, user_id, *args)
            self._keywords.discard(deleted)
            self._version = previous
            return result

    async def search_snapshot(self, scope: SearchScope, *, full: bool = False) -> SearchSnapshot:
        """初筛不读取聊天正文、消息映射和关键词投影；命中后另开事务复核。"""
        return await asyncio.to_thread(self._sql.search_snapshot, scope, full)

    async def snapshot(self) -> MemorySnapshot:
        """读取一致正本快照供 Memory 判断权限和关联，不暴露 SQL 会话。"""
        return await asyncio.to_thread(self._sql.snapshot)

    async def read_contents_and_objects(self, content_ids: set[str]) -> tuple[list[ObjectRow], list[ContentRow]]:
        """按候选内容标识读取当前正本及所属对象，供选择复核。"""
        return await asyncio.to_thread(self._sql.read_contents_and_objects, content_ids)

    async def read_recalled(
        self, content_ids: set[str], *, include_related: bool, event_id: str | None
    ) -> MemorySnapshot:
        """读取当前命中、目标活动及所需关联材料，供召回后复核。"""
        return await asyncio.to_thread(
            self._sql.read_recalled, content_ids, include_related=include_related, event_id=event_id
        )

    async def delete_personal_memory(self, user_id: str) -> int:
        """在删除正本前清除投影，失败保留正本供重试定位片段。"""

        def delete():
            (count,) = self._transfer_and_discard(
                _transfer.delete_personal, user_id, self._vector_index.delete_personal
            )
            return count

        return await complete_owned(asyncio.to_thread(delete))

    async def export_personal_archive(self, user_id: str) -> dict:
        """读取归档所需的个人正本，不读取可重建索引。"""
        return await asyncio.to_thread(_transfer.snapshot, self._sql.engine, user_id)

    async def plan_personal_archive_replace(self, user_id: str, payload: dict) -> dict:
        return await asyncio.to_thread(_transfer.replacement, self._sql.engine, user_id, payload)

    async def check_personal_archive(self, payload: dict) -> None:
        await asyncio.to_thread(_transfer.check_import, self._sql.engine, payload)

    async def restore_personal_archive(self, user_id: str, preview_id: str, payload: dict, removed: dict) -> int:
        """恢复正本一次，随后可按相同身份续建并核对两路投影。"""
        rows = [dict(row, index_state="pending", index_config_hash=None) for row in payload["memories"]]
        fragments = [
            fragment_row(fragment, self._config.config_hash)
            for node in rows
            for fragment in split_content(node, self.chunker_version)
        ]
        nodes, stored, imported = await asyncio.to_thread(
            self._transfer_and_discard,
            _transfer.apply,
            user_id,
            preview_id,
            {**payload, "memories": rows},
            removed,
            fragments,
        )
        if {row["id"] for row in fragments} != {row["id"] for row in stored}:
            raise IndexConfigurationConflict("archive projection does not cover the restored contents")
        obsolete = await asyncio.to_thread(_transfer.obsolete_chunks, self._sql.engine, removed.get("chunks", []))
        await asyncio.to_thread(self._vector_index.delete_personal, user_id, obsolete)
        await self._ensure_index(nodes, stored)
        await self.verify_contents({row["id"] for row in rows})
        await asyncio.to_thread(self._verify_archive_lexical, stored)
        return imported

    def _verify_archive_lexical(self, fragments):
        expected = {row["id"]: row for row in lexical_rows(fragments)}
        with self._sql.engine.connect() as db:
            for batch in _transfer.batches(list(expected)):
                for saved in db.execute(_transfer.chunks.select().where(_transfer.chunks.c.id.in_(batch))).mappings():
                    row = expected.pop(saved["id"])
                    if any(saved[key] != value for key, value in row.items()):
                        raise IndexConfigurationConflict("archive keyword projection differs from the content")
        if expected:
            raise IndexConfigurationConflict("archive keyword projection is incomplete")

    def _read_and_rank(self, query: str, allowed: set[str], limit: int):
        with self._keyword_lock:
            self._version = self._sql.sync_keywords(self._keywords, self._version, self._wait_for_scores)
            with self._scores_done:
                self._scoring += 1
        try:
            if not allowed <= self._keywords.lengths.keys():
                raise IndexConfigurationConflict("requested projection is not ready")
            return self._keywords.search(query, allowed, limit)
        finally:
            with self._scores_done:
                self._scoring -= 1
                if not self._scoring:
                    self._scores_done.notify_all()

    async def recall(
        self,
        query: str,
        allowed_chunk_ids: set[str],
        vector_limit: int,
        keyword_limit: int,
    ) -> tuple[list[VectorHit], list[KeywordHit]]:
        """仅在 SQL 授权集合内执行双路召回，向量逐条核对留在写入和离线检查。"""
        if not allowed_chunk_ids:
            return [], []
        lexical = await asyncio.to_thread(self._read_and_rank, query, allowed_chunk_ids, keyword_limit)
        response = await self._embeddings.aembed_documents([query])
        if len(response) != 1:
            raise ValueError("query embedding response must contain exactly one vector")
        vector = normalize(response[0], self._config.dimensions)
        hits = await asyncio.to_thread(self._vector_index.query, vector, allowed_chunk_ids, vector_limit)
        return hits, lexical

    async def resolve_ranked(self, ranked: list[str]) -> list[str]:
        return await asyncio.to_thread(self._sql.resolve_ranked, ranked) if ranked else []

    async def verify_ready(self, content_ids: set[str]) -> None:
        """从新读事务确认将要交付的内容仍然就绪。"""
        if content_ids:
            await asyncio.to_thread(self._sql.verify_ready, content_ids)

    async def verify_contents(self, content_ids: set[str]) -> None:
        """归档恢复完成前逐条核对正本状态与向量投影。"""
        if not content_ids:
            return
        nodes, rows = await asyncio.to_thread(self._sql.read_content_projections, content_ids)
        if {n["id"] for n in nodes} != content_ids or {r["content_id"] for r in rows} != content_ids:
            raise IndexConfigurationConflict("content or projection missing")
        if any(n["index_state"] != "ready" for n in nodes) or any(r["index_state"] != "ready" for r in rows):
            raise IndexConfigurationConflict("content or projection pending")
        await asyncio.to_thread(self._vector_index.verify, rows, nodes)
