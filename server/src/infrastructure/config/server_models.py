"""仅服务端调用的模型配置；管理端与运行时使用相同的供应商工厂。"""

from typing import Any
from urllib.parse import urlsplit

from src.infrastructure.models.decision.interface import DecisionAPIFactory
from src.infrastructure.models.embedding.interface import EmbeddingAPIFactory
from src.infrastructure.models.rerank.interface import RerankAPIFactory

SERVER_MODEL_COLLECTIONS = {
    "embedding": "available_embeddings",
    "decision": "available_decision_models",
    "rerank": "available_rerankers",
}


class ServerModelDraftError(ValueError):
    """管理端模型草稿结构非法，拒绝保存并返回可读错误。"""


def validate_server_model(kind: str, config: dict[str, Any]) -> None:
    """校验已解析密钥的接口配置，不发送请求，也不创建或重建索引。"""
    if kind == "decision":
        DecisionAPIFactory.create_interface(config)
        return
    if kind == "rerank":
        RerankAPIFactory.create_interface(config)
        return
    for field in ("api_type", "model", "api_key", "base_url"):
        value = config.get(field)
        if not isinstance(value, str) or not value.strip() or value.startswith("$"):
            raise ValueError(f"{field} 必须是已解析的非空字符串")
    url = urlsplit(config["base_url"])
    if url.scheme not in {"http", "https"} or not url.netloc or url.username or url.password:
        raise ValueError("base_url 必须是不含凭据的 HTTP 或 HTTPS 基础地址")
    if url.query or url.fragment:
        raise ValueError("base_url 不得包含查询参数或片段")
    try:
        EmbeddingAPIFactory.create_interface(config)
    except (ValueError, TypeError) as exc:
        raise ValueError("嵌入接口类型或调用参数非法") from exc
