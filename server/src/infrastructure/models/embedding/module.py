"""由 LLMService 注册的嵌入调用模块。"""

import asyncio

from src.infrastructure.models.metering import model_origin
from src.utils.logger import get_logger

from .interface import EmbeddingClient

logger = get_logger(__name__)


class EmbeddingModule:
    """绑定业务模块名称和供应商接口，不使用提示模板或客户端回退。"""

    def __init__(self, name: str, interface: EmbeddingClient) -> None:
        """绑定已创建的接口；模型标识必须显式提供。"""
        if not isinstance(name, str) or not name.strip():
            raise ValueError("嵌入模块名称不能为空")
        if not isinstance(interface.model, str) or not interface.model.strip():
            raise ValueError("嵌入接口必须提供模型标识")
        self.name = name
        self.interface = interface

    @property
    def model(self) -> str:
        """返回实际调用模型标识，供持久索引核验配置。"""
        return self.interface.model

    async def aembed_documents(self, texts: list[str]) -> list[list[float]]:
        """批量嵌入文本；记录失败类型后原样传播，不记录正文或凭据。"""
        try:
            if not isinstance(texts, list) or any(not isinstance(text, str) for text in texts):
                raise TypeError("嵌入输入必须为字符串列表")
            with model_origin(self.name):
                return await self.interface.aembed_documents(texts)
        except asyncio.CancelledError:
            logger.debug("嵌入调用取消 module=%s", self.name)
            raise
        except Exception as exc:
            logger.error("嵌入调用失败 module=%s error=%s", self.name, type(exc).__name__)
            raise
