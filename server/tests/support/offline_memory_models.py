"""离线启动验收使用的记忆模型接口，写入、索引和重排模块仍由真实运行时装配。"""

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
