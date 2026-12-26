"""DashScope 文本重排协议。"""

import asyncio
import math
from dataclasses import dataclass
from typing import Any, Protocol
from urllib.parse import urlsplit

import httpx

from src.infrastructure.models.metering import provider_attempt


@dataclass(frozen=True)
class RerankHit:
    index: int
    score: float


RerankResponse = tuple[RerankHit, ...]


class RerankAPIInterface(Protocol):
    async def rerank(self, query: str, texts: tuple[str, ...]) -> RerankResponse: ...


class BailianRerankInterface:
    """使用显式配置的 HTTPS 端点调用百炼文本重排模型。"""

    def __init__(self, config: dict[str, Any]) -> None:
        self.endpoint = _required(config, "endpoint")
        self.api_key = _required(config, "api_key")
        self.model = _required(config, "model")
        parsed = urlsplit(self.endpoint)
        if parsed.scheme != "https" or not parsed.hostname or parsed.username is not None:
            raise ValueError("重排端点必须为不含凭据的 HTTPS 地址")
        if parsed.query or parsed.fragment:
            raise ValueError("重排端点不得包含查询参数或片段")
        self.timeout = config.get("timeout_seconds")
        if not _finite_number(self.timeout) or self.timeout <= 0:
            raise ValueError("重排调用超时必须为有限正数")

    async def rerank(self, query: str, texts: tuple[str, ...]) -> RerankResponse:
        payload = {
            "model": self.model,
            "input": {"query": query, "documents": texts},
            "parameters": {"top_n": len(texts), "return_documents": False},
        }
        async with httpx.AsyncClient(timeout=self.timeout) as client:
            with provider_attempt("rerank", self.model) as report:
                response = await asyncio.wait_for(
                    client.post(self.endpoint, headers={"Authorization": f"Bearer {self.api_key}"}, json=payload),
                    timeout=self.timeout,
                )
                report.headers(response)
                response.raise_for_status()
                data = response.json()
                report.body(data)
                return _parse_response(data, len(texts))


def _required(config: dict[str, Any], name: str) -> str:
    value = config.get(name)
    if not isinstance(value, str) or not value.strip() or value.lstrip().startswith("$"):
        raise ValueError(f"重排模型配置缺少有效字段 {name}")
    return value


def _finite_number(value: Any) -> bool:
    try:
        return type(value) in (int, float) and math.isfinite(value)
    except OverflowError:
        return False


def _parse_response(data: Any, count: int) -> RerankResponse:
    output = data.get("output") if isinstance(data, dict) and not data.get("code") else None
    results = output.get("results") if isinstance(output, dict) else None
    if not isinstance(results, list) or any(not isinstance(result, dict) for result in results):
        raise ValueError("百炼重排响应缺少有效的 output.results")
    hits = tuple(RerankHit(result.get("index"), result.get("relevance_score")) for result in results)
    validate_hits(hits, count)
    return tuple(RerankHit(hit.index, float(hit.score)) for hit in hits)


def validate_hits(hits: RerankResponse, count: int) -> None:
    if not isinstance(hits, tuple):
        raise ValueError("重排结果必须为元组")
    seen = set()
    for hit in hits:
        if not isinstance(hit, RerankHit) or type(hit.index) is not int or not 0 <= hit.index < count:
            raise ValueError("重排结果包含非法索引")
        if hit.index in seen:
            raise ValueError("重排结果包含重复索引")
        if not _finite_number(hit.score):
            raise ValueError("重排结果分数必须为有限数值")
        seen.add(hit.index)


class RerankAPIFactory:
    """按配置创建重排供应商接口。"""

    @staticmethod
    def create_interface(config: dict[str, Any]) -> RerankAPIInterface:
        if not isinstance(config, dict) or config.get("api_type", "bailian") != "bailian":
            raise ValueError("未知重排模型接口类型或配置格式")
        return BailianRerankInterface(config)
