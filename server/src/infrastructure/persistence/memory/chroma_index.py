"""记忆专用 Chroma 适配；使用显式向量，不隐式调用嵌入模型。"""

import hashlib
import json
from dataclasses import asdict, dataclass
from functools import cached_property
from pathlib import Path

import chromadb
from chromadb.config import Settings
from chromadb.errors import NotFoundError

from .errors import IndexConfigurationConflict
from .records import ChunkRow, ContentRow, VectorHit


@dataclass(frozen=True)
class IndexConfig:
    embedding_model: str
    dimensions: int
    vector_collection: str
    tokenizer_version: str = "bench22-cjk-unigram-bigram-v1"
    chunker_version: str = "whole-content-v1"
    schema_version: int = 1

    def __post_init__(self) -> None:
        if type(self.dimensions) is not int or self.dimensions <= 0:
            raise ValueError("index dimensions must be positive")
        for name in ("embedding_model", "vector_collection", "tokenizer_version", "chunker_version"):
            value = getattr(self, name)
            if not isinstance(value, str) or not value.strip():
                raise ValueError(f"invalid index configuration: {name}")
        if self.schema_version != 1:
            raise ValueError("unsupported index schema")

    @cached_property
    def config_hash(self) -> str:
        return hashlib.sha256(json.dumps(asdict(self), sort_keys=True).encode()).hexdigest()

    def manifest(self) -> dict[str, str | int]:
        return {**asdict(self), "config_hash": self.config_hash}


def _client(directory: str | Path) -> chromadb.ClientAPI:
    return chromadb.PersistentClient(
        path=str(Path(directory) / "chroma"), settings=Settings(anonymized_telemetry=False)
    )


def initialize_index(directory: str | Path, config: IndexConfig) -> "ChromaMemoryIndex":
    """仅显式初始化新索引；已有清单或集合不匹配时拒绝覆盖。"""
    directory = Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    manifest = directory / "index.json"
    if manifest.exists():
        return ChromaMemoryIndex(directory, config)
    collection = _client(directory).get_or_create_collection(
        name=config.vector_collection,
        embedding_function=None,
        metadata={"config_hash": config.config_hash, "hnsw:space": "cosine"},
    )
    if (collection.metadata or {}).get("config_hash") != config.config_hash or collection.count():
        raise IndexConfigurationConflict("existing collection cannot initialize a new manifest")
    # 独占创建，不覆盖其他进程的配置；中断造成不完整清单时启动明确失败。
    with manifest.open("x", encoding="utf-8") as handle:
        json.dump(config.manifest(), handle, ensure_ascii=False, sort_keys=True)
    return ChromaMemoryIndex(directory, config)


class ChromaMemoryIndex:
    def __init__(self, directory: str | Path, config: IndexConfig) -> None:
        """打开已有清单与集合；不调用嵌入客户端，不隐式初始化新索引。"""
        self.directory = Path(directory)
        self.config = config
        self._check_manifest()
        self.client = _client(directory)
        try:
            self.collection = self.client.get_collection(name=config.vector_collection, embedding_function=None)
        except NotFoundError as error:
            raise IndexConfigurationConflict("记忆向量集合缺失，请离线重建索引") from error
        self._check_collection()

    def _check_manifest(self) -> None:
        try:
            manifest = json.loads((self.directory / "index.json").read_text(encoding="utf-8"))
        except (OSError, UnicodeError, json.JSONDecodeError) as error:
            raise IndexConfigurationConflict("记忆索引清单无法读取，请检查清单并离线重建索引") from error
        if manifest != self.config.manifest():
            raise IndexConfigurationConflict("index manifest mismatch; explicit rebuild required")

    def _check_collection(self) -> None:
        if (self.collection.metadata or {}).get("config_hash") != self.config.config_hash:
            raise IndexConfigurationConflict("Chroma collection configuration mismatch")

    def upsert(self, rows: list[ChunkRow], vectors: list[list[float]], nodes: list[ContentRow]) -> None:
        """按稳定片段 ID 写入向量及过滤元数据，并核对实际持久化结果。

        由 MemoryStore 调用；向量须已校验数量、维度及数值。失败原样传播，
        可能已有部分记录写入，调用方用相同 ID 重试；不修改 SQL 状态。
        """
        self._check_manifest()
        self._check_collection()
        nodes_by_id = {n["id"]: n for n in nodes}
        metadatas = [self._metadata(nodes_by_id[r["content_id"]]) for r in rows]
        self.collection.upsert(
            ids=[r["id"] for r in rows],
            embeddings=vectors,
            documents=[r["chunk_text"] for r in rows],
            metadatas=metadatas,
        )
        self.verify(rows, nodes)

    def _metadata(self, node: ContentRow) -> dict[str, str]:
        result = {
            "content_id": node["id"],
            "object_id": node["object_id"],
            "owner_character_id": node["owner_character_id"],
            "visibility": node["visibility"],
            "config_hash": self.config.config_hash,
        }
        if node["subject_user_id"] is not None:
            result["subject_user_id"] = node["subject_user_id"]
        return result

    def verify(self, rows: list[ChunkRow], nodes: list[ContentRow]) -> None:
        """就绪来源重试时也确认向量未缺失，不以 SQL 状态冒充索引完好。"""
        self._check_manifest()
        self._check_collection()
        by_id = {n["id"]: n for n in nodes}
        for offset in range(0, len(rows), 300):
            self._verify_batch(rows[offset : offset + 300], by_id)

    def _verify_batch(self, rows, by_id):
        saved = self.collection.get(ids=[r["id"] for r in rows], include=["documents", "metadatas"])
        actual = {key: (text, meta) for key, text, meta in zip(saved["ids"], saved["documents"], saved["metadatas"])}
        for row in rows:
            if actual.get(row["id"]) != (row["chunk_text"], self._metadata(by_id[row["content_id"]])):
                raise IndexConfigurationConflict("Chroma projection missing or inconsistent; explicit rebuild required")

    def prewarm(self) -> None:
        """装配服务时加载非空向量图。仅使用本地单位向量，不读取正文或调用模型。"""
        if self.collection.count():
            self.collection.query(
                query_embeddings=[[1.0] + [0.0] * (self.config.dimensions - 1)],
                n_results=1,
                include=["distances"],
            )

    def query(self, query_vector: list[float], allowed_chunk_ids: set[str], limit: int) -> list[VectorHit]:
        """按明确片段集合限制检索，禁止先全库 Top-K 再过滤。"""
        self._check_manifest()
        self._check_collection()
        if not allowed_chunk_ids:
            return []
        result = self.collection.query(
            query_embeddings=[query_vector],
            ids=sorted(allowed_chunk_ids),
            n_results=min(limit, len(allowed_chunk_ids)),
            include=["distances"],
        )
        return sorted(
            [VectorHit(key, float(distance)) for key, distance in zip(result["ids"][0], result["distances"][0])],
            key=lambda hit: (hit.distance, hit.chunk_id),
        )

    def delete_personal(self, user_id: str, ids: list[str]) -> None:
        """仅删除本次替换登记、且仍归目标账号所有的片段。"""
        self._check_manifest()
        self._check_collection()
        for offset in range(0, len(ids), 300):
            selected = ids[offset : offset + 300]
            where = {"subject_user_id": user_id}
            self.collection.delete(ids=selected, where=where)
            if self.collection.get(ids=selected, include=[])["ids"]:
                raise IndexConfigurationConflict("replaced archive vectors have not been removed")
