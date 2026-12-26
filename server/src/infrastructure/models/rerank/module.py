"""统一注册的重排模块，校验发送的文本与返回的编号和分数。"""

from src.infrastructure.models.metering import model_origin
from src.utils.logger import get_logger

from .interface import RerankAPIInterface, RerankResponse, validate_hits

logger = get_logger(__name__)


class RerankModule:
    def __init__(self, name: str, interface: RerankAPIInterface) -> None:
        if not isinstance(name, str) or not name.strip():
            raise ValueError("重排模块名称不能为空")
        self.name = name
        self.interface = interface

    async def rerank(self, query: str, texts: tuple[str, ...]) -> RerankResponse:
        if not isinstance(query, str) or not query.strip():
            raise ValueError("重排查询必须为非空字符串")
        if not isinstance(texts, tuple) or not texts or any(not isinstance(t, str) or not t.strip() for t in texts):
            raise ValueError("重排材料必须为非空字符串组成的非空元组")
        try:
            with model_origin(self.name):
                hits = await self.interface.rerank(query, texts)
            validate_hits(hits, len(texts))
        except Exception as exc:
            logger.error("重排调用失败 module=%s error=%s", self.name, type(exc).__name__)
            raise
        return hits
