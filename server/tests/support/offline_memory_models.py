"""离线启动验收使用的记忆模型接口，写入、索引和重排模块仍由真实运行时装配。"""

from src.agent_runtime.chat_memory import open_chat_memory_store
from src.infrastructure.models.rerank import RerankHit

EMBEDDING_DIMENSIONS = 2


class OfflineMemoryEmbedding:
    def __init__(self, model: str) -> None:
        self.model = model

    async def aembed_documents(self, texts: list[str]) -> list[list[float]]:
        return [[1.0, 0.0] for _ in texts]


class OfflineMemoryReranker:
    async def rerank(self, query: str, texts: tuple[str, ...]) -> tuple[RerankHit, ...]:
        return tuple(RerankHit(index, 1 / (index + 1)) for index in range(len(texts)))


def initialize_memory_before_seeding_history(config: dict) -> None:
    """为恢复测试准备已初始化的记忆目录，再由调用方登记待写材料。"""
    memory = config["agent_runtime"]["chat_memory"]
    model = config["llm_service"]["available_embeddings"][memory["embedding"]["name"]]["model"]
    open_chat_memory_store(memory, OfflineMemoryEmbedding(model), create=True)
