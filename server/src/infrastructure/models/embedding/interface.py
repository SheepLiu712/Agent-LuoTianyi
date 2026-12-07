"""嵌入接口契约与工厂；复用现有供应商传输实现。"""

from typing import Any, Protocol

from src.infrastructure.models.embedding.siliconflow import SiliconFlowEmbeddings


class EmbeddingClient(Protocol):
    """供应商嵌入接口；model 必须与实际请求使用的模型一致。"""

    model: str

    async def aembed_documents(self, texts: list[str]) -> list[list[float]]:
        """返回与输入同序、等长的向量列表，调用失败直接传播。"""
        ...


class EmbeddingAPIFactory:
    """按显式供应商配置创建接口，不创建数据库或索引。"""

    @staticmethod
    def create_interface(config: dict[str, Any]) -> EmbeddingClient:
        """接收 api_type 与既有嵌入客户端参数；非法配置立即失败。"""
        options = dict(config)
        if options.pop("api_type", "siliconflow") != "siliconflow":
            raise ValueError("未知的嵌入接口类型")
        if not isinstance(options.get("model"), str) or not options["model"].strip():
            raise ValueError("嵌入配置缺少 model")
        return SiliconFlowEmbeddings(**options)
