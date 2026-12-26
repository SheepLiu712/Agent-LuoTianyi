"""百炼 System One 专用协议；只发送结构化选择题，不调用聊天补全。"""

import asyncio
import math
import time
from dataclasses import dataclass
from typing import Any, Protocol
from urllib.parse import urlsplit

import httpx

from src.infrastructure.models.metering import provider_attempt


@dataclass(frozen=True)
class DecisionResponse:
    """供应商选择结果及计量数据，供模块记录诊断，不进入技能输出。"""

    choice: int
    model: str
    request_id: str
    input_tokens: int
    provider_latency_ms: float
    elapsed_ms: float


class DecisionAPIInterface(Protocol):
    """供应商结构化选择接口。"""

    async def choose(self, state: str, choices: tuple[str, ...]) -> DecisionResponse: ...


class BailianDecisionInterface:
    """调用显式配置的 /systemone 端点，失败不重试或更换模型。"""

    def __init__(self, config: dict[str, Any]) -> None:
        self.endpoint = required(config, "endpoint")
        self.api_key = required(config, "api_key")
        self.model = required(config, "model")
        parsed = urlsplit(self.endpoint)
        if parsed.scheme != "https" or not parsed.netloc or parsed.username or parsed.password:
            raise ValueError("决策端点必须为不含凭据的 HTTPS 地址")
        if parsed.path.rstrip("/") != "/compatible-mode/v1/systemone" or parsed.query or parsed.fragment:
            raise ValueError("决策端点必须为完整 System One 路径")
        if self.model != "decision-model":
            raise ValueError("当前仅支持正式版 decision-model")
        self.timeout = config.get("timeout_seconds", 30.0)
        if type(self.timeout) not in (int, float) or not math.isfinite(self.timeout) or self.timeout <= 0:
            raise ValueError("决策调用超时必须为有限正数")

    async def choose(self, state: str, choices: tuple[str, ...]) -> DecisionResponse:
        """一次前向调用返回选项编号；超时、HTTP 或报文错误原样传播。"""
        started = time.perf_counter()
        payload = {
            "model": self.model,
            "state": state,
            "questions": {
                "decision": {
                    "type": "choice",
                    "instructions": "依据业务状态选择唯一最符合的选项。",
                    "criteria": {str(i): text for i, text in enumerate(choices)},
                }
            },
        }
        async with httpx.AsyncClient(timeout=self.timeout) as client:
            with provider_attempt("decision", self.model) as report:
                response = await asyncio.wait_for(
                    client.post(
                        self.endpoint,
                        headers={"Authorization": f"Bearer {self.api_key}"},
                        json=payload,
                    ),
                    timeout=self.timeout,
                )
                report.headers(response)
                response.raise_for_status()
                data = response.json()
                report.body(data)
                return parse_response(data, len(choices), self.model, (time.perf_counter() - started) * 1000)


def required(config: dict[str, Any], name: str) -> str:
    """拒绝缺失、空白和未展开环境变量，不在错误中输出配置值。"""
    value = config.get(name)
    if not isinstance(value, str) or not value.strip() or value.startswith("$"):
        raise ValueError(f"决策模型配置缺少有效字段: {name}")
    return value


def parse_response(data: Any, count: int, model: str, elapsed_ms: float) -> DecisionResponse:
    """校验唯一题目、选项、实际模型及计量，不从非法结果推断 false。"""
    if not isinstance(data, dict) or data.get("model") != model:
        raise ValueError("决策响应模型不匹配")
    answers = data.get("answers")
    if not isinstance(answers, dict) or set(answers) != {"decision"}:
        raise ValueError("决策响应题目不匹配")
    answer = answers["decision"]
    if not isinstance(answer, dict) or answer.get("type") != "choice":
        raise ValueError("决策响应不是 choice")
    option = answer.get("choice")
    if not isinstance(option, str) or option not in {str(i) for i in range(count)}:
        raise ValueError("决策响应选项非法")
    usage = data.get("usage")
    tokens = usage.get("input_tokens") if isinstance(usage, dict) else None
    latency = data.get("latency_ms")
    if type(tokens) is not int or tokens < 0:
        raise ValueError("决策响应缺少合法用量")
    if type(latency) not in (int, float) or not math.isfinite(latency) or latency < 0:
        raise ValueError("决策响应耗时非法")
    request_id = data.get("request_id")
    if not isinstance(request_id, str) or not request_id.strip():
        raise ValueError("决策响应缺少 request_id")
    return DecisionResponse(int(option), model, request_id, tokens, float(latency), elapsed_ms)


class DecisionAPIFactory:
    """按配置创建决策供应商接口。"""

    @staticmethod
    def create_interface(config: dict[str, Any]) -> DecisionAPIInterface:
        if config.get("api_type", "bailian-systemone") != "bailian-systemone":
            raise ValueError("未知决策模型接口类型")
        return BailianDecisionInterface(config)
