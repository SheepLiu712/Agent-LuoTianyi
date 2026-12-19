"""
向量存储模块

管理洛天依知识库的向量化存储和检索
"""

import asyncio
import os
import threading
import time
import uuid
from abc import ABC, abstractmethod
from collections.abc import Mapping
from concurrent.futures import ThreadPoolExecutor
from contextvars import copy_context
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

import chromadb
from chromadb.config import Settings

from src.infrastructure.models.embedding.siliconflow import SiliconFlowEmbeddings
from src.infrastructure.observability.retrieval_timing import record_retrieval_phase, retrieval_phase
from src.utils.logger import get_logger
from src.utils.server_paths import resolve_server_path

# 单用户记录删除的分页大小：避免 n_results 上限造成的静默截断。
_USER_RECORD_PAGE_SIZE = 1000


def _reported_delete_count(result: Any) -> Optional[int]:
    """读取删除接口报告的计数；不保证它代表实际移除的唯一记录数。"""
    if isinstance(result, Mapping):
        deleted = result.get("deleted")
        if isinstance(deleted, int):
            return deleted
    return None


class BaseDocument(ABC):
    """文档基类"""

    def __init__(self):
        self.content: str = ""
        self.id: Optional[str] = None
        self.timestamp: Optional[str] = None
        self.metadata: Dict[str, Any] = {}

    @abstractmethod
    def get_content(self) -> str:
        """获取文档内容"""
        pass

    @abstractmethod
    def get_metadata(self) -> Dict[str, Any]:
        """获取文档元数据"""
        pass


class Document(BaseDocument):
    def __init__(self, content: str, metadata: Dict, id: Optional[str] = None):
        self.content = content
        self.metadata = metadata
        if "user_id" not in self.metadata:
            raise ValueError("文档的metadata中必须包含'user_id'字段")
        self.id = id

    def get_content(self) -> str:
        return self.content

    def get_metadata(self) -> Dict[str, Any]:
        return self.metadata


class VectorStore(ABC):
    """向量存储基类"""

    @property
    def enabled(self) -> bool:
        """默认真实向量实现处于启用状态。"""
        return True

    @abstractmethod
    def add_documents(self, documents: List[BaseDocument]) -> List[str]:
        """添加文档到向量库"""
        pass

    def upsert_documents(self, documents: List[BaseDocument], ids: List[str], *, embeddings=None) -> List[str]:
        """按调用方提供的稳定 ID 幂等写入；旧实现须显式选择支持。"""
        raise NotImplementedError("vector store does not support deterministic upsert")

    async def prepare_embeddings(self, texts: list[str]) -> list[list[float]]:
        """Prepare the complete projection before any canonical memory writes."""
        raise NotImplementedError("vector store does not support prepared embeddings")

    @abstractmethod
    async def search(self, user_id: str, query: str, k: int = 5, **kwargs) -> List[Tuple[BaseDocument, float]]:
        """搜索相似文档"""
        pass

    async def embed_query(self, query: str) -> list[float]:
        """生成可在本次召回的多个授权范围内复用的查询向量。"""
        raise NotImplementedError("vector store does not support query embeddings")

    @abstractmethod
    def delete_documents(self, doc_ids: List[str]) -> bool:
        """删除文档"""
        pass

    @abstractmethod
    def update_document(self, doc_id: str, document: BaseDocument) -> bool:
        """更新文档"""
        pass

    @abstractmethod
    def get_document_by_id(self, doc_ids: List[str]) -> List[BaseDocument]:
        """通过ID获取文档"""
        pass

    @abstractmethod
    def delete_user_records(self, user_id: str) -> int:
        """删除指定用户的所有记录，返回删除的记录数"""
        pass

    def delete_user_records_strict(self, user_id: str) -> int:
        """Delete one user's vectors and surface storage failures."""
        return self.delete_user_records(user_id)

    def list_user_documents(self, user_id: str) -> list[dict]:
        """仅供内部迁移恢复：完整分页列出本人 id/content/metadata/embedding。"""
        raise NotImplementedError("vector store does not support complete user snapshots")


class VectorStoreDisabledError(RuntimeError):
    """配置主动关闭向量投影，不能伪造索引成功。"""


class VectorDeletionUnavailable(RuntimeError):
    """向量关闭期间无法确认既有索引已被清除。"""


class DisabledVectorStore(VectorStore):
    """无 Chroma、embedding 或线程池的禁用实现；旧资料只作保守存在性检查。"""

    def __init__(self, config: Dict[str, Any]):
        self.persist_directory = resolve_server_path(config.get("vector_store_path", "./data/vector_store"))

    @property
    def enabled(self) -> bool:
        return False

    def add_documents(self, documents: List[BaseDocument]) -> List[str]:
        raise VectorStoreDisabledError("vector store is disabled")

    def upsert_documents(self, documents: List[BaseDocument], ids: List[str], *, embeddings=None) -> List[str]:
        raise VectorStoreDisabledError("vector store is disabled")

    async def prepare_embeddings(self, texts: list[str]) -> list[list[float]]:
        raise VectorStoreDisabledError("vector store is disabled")

    async def embed_query(self, query: str) -> list[float]:
        raise VectorStoreDisabledError("vector store is disabled")

    async def search(self, user_id: str, query: str, k: int = 5, **kwargs) -> List[Tuple[BaseDocument, float]]:
        return []

    def get_document_by_id(self, doc_ids: List[str]) -> List[BaseDocument]:
        return []

    def update_document(self, doc_id: str, document: BaseDocument) -> bool:
        raise VectorStoreDisabledError("vector store is disabled")

    def delete_documents(self, doc_ids: List[str]) -> bool:
        self._require_no_persisted_vectors()
        return True

    def delete_user_records(self, user_id: str) -> int:
        return self.delete_user_records_strict(user_id)

    def delete_user_records_strict(self, user_id: str) -> int:
        self._require_no_persisted_vectors()
        return 0

    def list_user_documents(self, user_id: str) -> list[dict]:
        self._require_no_persisted_vectors()
        return []

    def _require_no_persisted_vectors(self) -> None:
        try:
            path = Path(self.persist_directory)
            if path.is_symlink():
                raise VectorDeletionUnavailable("disabled vector path is not a known empty directory")
            try:
                path.stat()
            except FileNotFoundError:
                return
            if not path.is_dir() or next(path.iterdir(), None) is not None:
                raise VectorDeletionUnavailable("enable vector store before deleting existing index data")
        except OSError as error:
            raise VectorDeletionUnavailable("cannot inspect disabled vector index") from error

    def close(self) -> None:
        """没有持有的外部资源；可重复关闭。"""


class ChromaVectorStore(VectorStore):
    """Chroma向量数据库实现 (Native Client)"""

    def __init__(self, config: Dict[str, Any]):
        """初始化Chroma向量存储

        Args:
            config: 配置字典
        """
        self.logger = get_logger(__name__)
        self.config = config

        # 配置参数
        self.persist_directory = str(resolve_server_path(config.get("vector_store_path", "./data/vector_store")))
        if not os.path.exists(self.persist_directory):
            os.makedirs(self.persist_directory, exist_ok=True)
        self.collection_name = config.get("collection_name", "luotianyi_memory")
        self.embedding_model_config = config.get("embedding_model", {})
        self.embedding_model_name = self.embedding_model_config.get("model", "BAAI/bge-large-zh-v1.5")
        self.api_key = self.embedding_model_config.get("api_key", None)

        # 专用线程池，避免 Chroma 的同步 HTTP 调用耗尽 asyncio 默认线程池
        max_workers = config.get("vector_store_threads", 4)
        self._executor = ThreadPoolExecutor(max_workers=max_workers, thread_name_prefix="chroma")
        self._embedding_slots = asyncio.Semaphore(max_workers)
        self._close_lock = threading.Lock()
        self._closed = False

        # 初始化Chroma客户端
        self.client = None
        self.collection = None
        try:
            self._init_chroma()
        except BaseException:
            self._executor.shutdown(wait=True, cancel_futures=False)
            self._closed = True
            raise

        self.logger.info(f"Chroma向量存储初始化完成: {self.collection_name}")

    def _init_chroma(self) -> None:
        """初始化Chroma客户端和集合"""
        try:
            # 初始化 Embedding 模型
            embedding_function = SiliconFlowEmbeddings(
                model=self.embedding_model_name,
                base_url=self.embedding_model_config.get(
                    "base_url",
                    "https://api.siliconflow.cn/v1",
                ),
                api_key=self.api_key,
                connect_timeout_seconds=self.embedding_model_config.get(
                    "connect_timeout_seconds",
                    5.0,
                ),
                request_timeout_seconds=self.embedding_model_config.get("request_timeout_seconds", 10.0),
                total_timeout_seconds=self.embedding_model_config.get("total_timeout_seconds", 30.0),
                max_attempts=self.embedding_model_config.get("max_attempts", 3),
                read_timeout_seconds=self.embedding_model_config.get(
                    "read_timeout_seconds",
                    10.0,
                ),
            )

            self._embedding_function = embedding_function

            # 创建客户端
            self.client = chromadb.PersistentClient(
                path=self.persist_directory, settings=Settings(anonymized_telemetry=False)
            )

            # 获取或创建集合
            self.collection = self.client.get_or_create_collection(
                name=self.collection_name,
                embedding_function=embedding_function,
                metadata={"description": "LuoTianyi Knowledge Base"},
            )

        except Exception as e:
            self.logger.error(f"Chroma初始化失败: {e}")
            raise

    def add_documents(self, documents: List[BaseDocument]) -> List[str]:
        """
        添加文档到向量库
        要求documents的metadata中包含"user_id"字段
        """
        for doc in documents:
            if "user_id" not in doc.get_metadata():
                raise ValueError("文档的metadata中必须包含'user_id'字段")
        ids = [str(uuid.uuid4()) for _ in documents]
        contents = [doc.get_content() for doc in documents]
        metadatas = [doc.get_metadata() for doc in documents]

        self.collection.add(documents=contents, metadatas=metadatas, ids=ids)

        self.logger.info(f"成功添加 {len(documents)} 个文档")
        return ids

    async def prepare_embeddings(self, texts: list[str]) -> list[list[float]]:
        if self._closed:
            raise RuntimeError("Vector store is closed")
        queued_at = time.perf_counter()
        async with self._embedding_slots:
            record_retrieval_phase("queue", queued_at)
            with retrieval_phase("embedding"):
                return await self._embedding_function.aembed_documents(texts)

    def upsert_documents(self, documents: List[BaseDocument], ids: List[str], *, embeddings=None) -> List[str]:
        if len(documents) != len(ids):
            raise ValueError("documents 与 ids 数量必须一致")
        for doc in documents:
            if "user_id" not in doc.get_metadata():
                raise ValueError("文档的metadata中必须包含'user_id'字段")
        existing = self.collection.get(ids=ids, include=["documents", "metadatas"])
        existing_by_id = {
            document_id: (content, metadata)
            for document_id, content, metadata in zip(
                existing.get("ids", []),
                existing.get("documents", []),
                existing.get("metadatas", []),
            )
        }
        for document, document_id in zip(documents, ids):
            persisted = existing_by_id.get(document_id)
            expected = (document.get_content(), document.get_metadata())
            if persisted is not None and persisted != expected:
                raise ValueError("vector identity conflicts with persisted document")
        self.collection.upsert(
            embeddings=embeddings,
            documents=[doc.get_content() for doc in documents],
            metadatas=[doc.get_metadata() for doc in documents],
            ids=ids,
        )
        return list(ids)

    async def embed_query(self, query: str) -> list[float]:
        return (await self.prepare_embeddings([query]))[0]

    async def _run_search_work(self, work):
        context = copy_context()
        queued_at = time.perf_counter()

        def run():
            record_retrieval_phase("queue", queued_at)
            return work()

        return await asyncio.get_running_loop().run_in_executor(self._executor, context.run, run)

    async def search(self, user_id: str, query: str, k: int = 5, **kwargs) -> List[Tuple[BaseDocument, float]]:
        """搜索相似文档 (异步)"""
        try:
            if self._closed:
                raise RuntimeError("Vector store is closed")

            embedding = kwargs.get("query_embedding")
            if embedding is None:
                embedding = await self.embed_query(query)

            def _do_query():
                with retrieval_phase("vector_search"):
                    return self.collection.query(
                        query_embeddings=[embedding],
                        n_results=k,
                        where={"user_id": user_id} if "where" not in kwargs else kwargs.get("where"),
                        **({"ids": kwargs["ids"]} if "ids" in kwargs else {}),
                    )

            results = await self._run_search_work(_do_query)

            search_results = []

            if results["ids"]:
                # Chroma 返回的是列表的列表 (因为可以批量查询)
                ids = results["ids"][0]
                documents = results["documents"][0]
                metadatas = results["metadatas"][0]
                distances = results["distances"][0]

                for i in range(len(ids)):
                    # 构造 Document 对象 (这里假设使用 LangChain Document 或自定义 BaseDocument 子类)
                    # 为了兼容性，我们返回一个简单的对象或字典，或者复用 BaseDocument 的实现
                    # 这里我们动态创建一个简单的对象

                    doc = Document(documents[i], metadatas[i], id=ids[i])

                    # Chroma 默认返回距离 (L2, Cosine 等)，需要根据 distance metric 转换
                    # 默认是 L2 (Squared L2)，越小越相似。
                    # 如果是 Cosine distance，也是越小越相似 (1 - cosine_similarity)。
                    # 这里直接返回 distance，由上层处理，或者简单转换为 score
                    score = 1.0 / (1.0 + distances[i])  # 简单的转换示例

                    search_results.append((doc, score))

            return search_results

        except Exception as e:
            import traceback

            traceback.print_exc()
            self.logger.error(f"文档搜索失败: {e}")
            raise

    def close(self) -> None:
        """Wait for all owned search work and release the dedicated executor."""
        with self._close_lock:
            if self._closed:
                return
            self._executor.shutdown(wait=True, cancel_futures=False)
            self._closed = True

    def delete_documents(self, doc_ids: List[str]) -> bool:
        """删除文档"""
        try:
            self.collection.delete(ids=doc_ids)
            self.logger.info(f"成功删除 {len(doc_ids)} 个文档")
            return True
        except Exception as e:
            self.logger.error(f"删除文档失败: {e}")
            return False

    def delete_user_records(self, user_id: str) -> int:
        """删除指定用户的所有记录并返回条数。

        分页删除以避免单次查询上限造成的静默截断。循环只在**再查一次返回空**时才结束——
        最后一页也必须由一次新的查询证实已删干净，否则这一页删除失败会被当成成功。
        若重新查询仍得到同一批 id，或删除接口报告 0，则抛出无进展错误。
        两页只部分重叠不判失败，继续删除剩余记录；计数不承诺并发写删下的事务快照语义。

        **循环没有绝对轮次上限**：保证的是"没有进展就失败"，不是"轮次一定有界"。
        无计数后端会记录已见页面；有计数后端只依赖删除返回值为 0 或相邻页面无变化。
        因此持续产生陈旧页面、持续并发写入或有计数页面交替等异常模型可能不会自行中止；
        这类情况应由调用方在上层设置超时，而不是在这里按固定轮次截断——正常删除的轮次与记录数成正比，
        固定上限会把记录较多的用户误判成失败。
        """
        deleted_count = 0
        previous_ids: Optional[frozenset[str]] = None
        # 仅用于不报告删除计数的后端：相邻页比较挡不住 A→B→A 这类交替陈旧页面。
        seen_pages: set[frozenset[str]] = set()
        # 仅用于不报告删除计数的后端：记录已计入的 id，避免非相邻重现的陈旧 id 被重复计数。
        counted_ids: set[str] = set()
        while True:
            # include=[] 只取 id：删除路径不需要 document/metadata/embedding，避免整页载荷进入内存。
            results = self.collection.get(where={"user_id": user_id}, limit=_USER_RECORD_PAGE_SIZE, include=[])
            doc_ids = [str(value) for value in (results.get("ids") or [])]
            if not doc_ids:
                break
            current_ids = frozenset(doc_ids)
            if current_ids == previous_ids or current_ids in seen_pages:
                raise RuntimeError(f"vector delete made no progress for user {user_id}")
            reported = _reported_delete_count(self.collection.delete(ids=doc_ids))
            if reported == 0:
                raise RuntimeError(f"vector delete made no progress for user {user_id}")
            if reported is None:
                seen_pages.add(current_ids)
                # 只累计从未计入过的 id：与上一页比较挡不住更早页面的 id 再次出现。
                deleted_count += len(current_ids - counted_ids)
                counted_ids.update(current_ids)
            else:
                deleted_count += reported
            previous_ids = current_ids
        self.logger.info(f"成功删除用户 {user_id} 的 {deleted_count} 条记录")
        return deleted_count

    def list_user_documents(self, user_id: str) -> list[dict]:
        """完整分页的内部恢复快照；embedding 数值不进入可移植归档。"""
        documents = []
        seen = set()
        offset = 0
        while True:
            result = self.collection.get(
                where={"user_id": user_id},
                limit=_USER_RECORD_PAGE_SIZE,
                offset=offset,
                include=["documents", "metadatas", "embeddings"],
            )
            ids = result.get("ids") or []
            if not ids:
                return documents
            columns = [result.get(key) for key in ("documents", "metadatas", "embeddings")]
            if any(values is None or len(values) != len(ids) for values in columns):
                raise ValueError("incomplete vector recovery snapshot")
            for identity, content, metadata, embedding in zip(ids, *columns):
                if identity in seen or not isinstance(metadata, dict) or metadata.get("user_id") != user_id:
                    raise ValueError("invalid vector recovery identity")
                if embedding is None:
                    raise ValueError("missing vector recovery embedding")
                documents.append(
                    {
                        "id": identity,
                        "content": content,
                        "metadata": dict(metadata),
                        "embedding": [float(value) for value in embedding],
                    }
                )
                seen.add(identity)
            offset += len(ids)

    def delete_user_records_strict(self, user_id: str) -> int:
        return self.delete_user_records(user_id)

    def update_document(self, doc_id: str, document: Document) -> bool:
        """更新文档

        Args:
            doc_id: 文档ID
            document: 新文档对象

        Returns:
            是否更新成功
        """
        # TODO: 实现文档更新逻辑
        try:
            self.collection.update(ids=[doc_id], documents=[document.content], metadatas=[document.metadata])
            self.logger.info(f"成功更新文档: {doc_id}")
            return True
        except Exception as e:
            self.logger.error(f"更新文档失败: {e}")
            return False

    def get_collection_info(self) -> Dict[str, Any]:
        """获取集合信息

        Returns:
            集合信息字典
        """
        # TODO: 返回集合统计信息
        try:
            count = self.collection.count()
            return {"name": self.collection_name, "document_count": count, "persist_directory": self.persist_directory}
        except Exception as e:
            self.logger.error(f"获取集合信息失败: {e}")
            return {}

    def get_document_by_id(self, doc_ids: List[str]) -> List[BaseDocument]:
        """通过ID获取文档"""
        try:
            docs = []
            for doc_id in doc_ids:
                if not isinstance(doc_id, str):
                    continue
                results = self.collection.get(ids=[doc_id])
                if results:
                    documents = results["documents"]
                    metadatas = results["metadatas"]
                    docs.append(Document(documents[0], metadatas[0], id=doc_id))
            return docs
        except Exception as e:
            self.logger.error(f"获取文档失败: {e}")
            return []


class VectorStoreFactory:
    """向量存储工厂类"""

    @staticmethod
    def create_vector_store(store_type: str, config: Dict[str, Any]) -> VectorStore:
        """创建向量存储实例

        Args:
            store_type: 存储类型
            config: 配置字典

        Returns:
            向量存储实例
        """
        enabled = config.get("enabled", True)
        if type(enabled) is not bool:
            raise TypeError("agent_runtime.vector_store.enabled 必须是布尔值")
        if not enabled:
            return DisabledVectorStore(config)
        if store_type.lower() == "chroma":
            return ChromaVectorStore(config)
        else:
            raise ValueError(f"不支持的向量存储类型: {store_type}")


vector_store: Optional[VectorStore] = None


def init_vector_store(config: Dict[str, Any]) -> VectorStore:
    """初始化向量存储"""
    global vector_store
    store_type = config.get("vector_store_type", "chroma")
    vector_store = VectorStoreFactory.create_vector_store(store_type, config)
    return vector_store


def clear_vector_store(expected: VectorStore | None = None) -> bool:
    """Clear the shared store only when it still refers to ``expected``."""
    global vector_store
    if expected is not None and vector_store is not expected:
        return False
    vector_store = None
    return True


def get_vector_store() -> VectorStore:
    """获取向量存储实例"""
    global vector_store
    if vector_store is None:
        raise ValueError("向量存储未初始化，请先调用 init_vector_store()")
    return vector_store
