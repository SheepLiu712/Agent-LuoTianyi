"""客户端模型委托的中立 interface 与错误语义。"""

from __future__ import annotations

import re
from typing import Any, Dict, Optional, Protocol

from src.domain.model_call import ModelCall
from src.utils.logger import get_logger

logger = get_logger(__name__)


class ClientLLMExecutionError(Exception):
    """客户端执行模型调用失败。"""

    def __init__(
        self, message: str = "", connection: Any = None, *, code: str = "CLIENT_ERROR", status: int | None = None
    ):
        self.code = code
        self.status_code = status
        super().__init__(message)
        self.connection = connection


class ClientLLMUnavailable(ClientLLMExecutionError):
    """用户没有可用的在线客户端连接。"""


class ClientLLMTimeout(ClientLLMExecutionError):
    """等待客户端返回模型响应超时。"""


class ClientLLMError(ClientLLMExecutionError):
    """客户端执行模型调用时返回了错误。"""


_CLIENT_REASONS = {
    "AUTH_REJECTED": "认证失败，请检查密钥和账号权限",
    "HTTP_ERROR": "模型接口拒绝请求，请检查接口地址和参数",
    "SERVER_ERROR": "模型服务返回错误",
    "CONNECTION_FAILED": "连接模型接口失败，请检查网络和接口地址",
    "REQUEST_FAILED": "模型请求发送失败",
    "TIMEOUT": "等待模型响应超时",
    "MODEL_DISABLED": "模型未启用或配置不完整",
    "MODEL_BUSY": "模型繁忙，请稍后重试",
    "MODEL_CAPABILITY_MISMATCH": "模型能力与请求不匹配",
    "MODEL_KIND_MISMATCH": "模型类型与请求不匹配",
    "INVALID_RESPONSE": "模型响应格式错误",
    "INVALID_INPUT": "请求参数无效",
    "INVALID_JSON": "模型返回的数据格式错误",
    "TRUNCATED_STREAM": "模型响应流中断",
    "BODY_LIMIT_EXCEEDED": "模型响应过长",
    "CANCELLED": "客户端已取消请求",
    "NO_KEY": "客户端未配置密钥",
    "NO_STREAM": "模型接口没有返回响应流",
    "STREAM_LIMIT": "模型输出达到长度上限",
    "CONTENT_FILTER": "模型服务触发内容过滤",
    "UNKNOWN": "客户端返回未知错误，请查看本地模型日志",
}
_MOBILE_ERRORS = {
    "no api key configured on client": "NO_KEY",
    "missing provider info": "MODEL_DISABLED",
    "LLM 配置不完整，请在 LLM 模型设置中重新保存": "MODEL_DISABLED",
    "Network request failed": "CONNECTION_FAILED",
    "模型接口没有返回响应流": "NO_STREAM",
    "模型流返回错误事件": "SERVER_ERROR",
    "模型流意外断开": "TRUNCATED_STREAM",
    "模型流未正常完成：length": "STREAM_LIMIT",
    "模型流未正常完成：content_filter": "CONTENT_FILTER",
}


def stream_response_error(raw: object, status: object) -> ClientLLMError:
    """仅保留已知分类或 HTTP 状态，丢弃客户端自由文本。"""
    text = raw.removeprefix("Error: ") if isinstance(raw, str) else ""
    match = re.match(r"^(?:LLM provider returned )?HTTP ([45][0-9]{2})(?:$|[: ])", text)
    if match:
        status = int(match[1])
    if type(status) is int and 400 <= status <= 599:
        reason = {
            401: "认证失败，请检查密钥",
            403: "访问被拒绝，请检查账号权限",
            404: "请检查接口地址和模型名称",
            429: "请检查请求频率和额度",
        }.get(status, "请检查模型服务和请求参数")
        return ClientLLMError(f"HTTP {status}，{reason}", code="HTTP_ERROR", status=status)
    code = _MOBILE_ERRORS.get(text, text)
    if code not in _CLIENT_REASONS:
        code = "UNKNOWN"
    return ClientLLMError(_CLIENT_REASONS[code], code=code)


class ClientModelExecutor(Protocol):
    """模型模块可选使用的客户端委托 seam。"""

    async def delegate(
        self,
        *,
        call: ModelCall,
        module: str,
        model_type: str,
        prompt: str | list[dict[str, str]],
        params: Optional[Dict[str, Any]],
        model_kind: str = "llm",
        enable_thinking: bool = False,
        use_json: bool = False,
        image_base64: Optional[str] = None,
        audio_base64: Optional[str] = None,
        stream: bool = False,
        on_delta=None,
    ) -> Optional[Dict[str, Any]]:
        """把一次模型调用委托给用户客户端；不可用时返回 ``None``。"""

    async def notify_user(self, user_id: str, message: str, connection: Any = None) -> None:
        """向本次委托所属连接发送降级通知。"""


_KEY_ERROR_MARKERS = (
    "401",
    "403",
    "invalid api key",
    "api key",
    "authentication",
    "unauthorized",
    "access denied",
    "bad key",
    "permission denied",
    "arrearage",
    "overdue payment",
    "account in good standing",
    "no api key configured",
)


def _looks_like_key_error(text: str) -> bool:
    lowered = (text or "").lower()
    return any(marker in lowered for marker in _KEY_ERROR_MARKERS)


def build_fallback_notice(exc: Exception) -> str:
    """生成客户端执行失败后的聊天提示。"""
    text = str(exc or "")
    if _looks_like_key_error(text):
        return "你的 LLM API Key 或账户存在问题（无效/未授权/欠费等），已自动改用服务端配置继续处理。"
    reason = "等待客户端响应超时" if isinstance(exc, ClientLLMTimeout) else "客户端模型调用失败"
    return f"{reason}，已自动改用服务端配置继续处理。"


async def notify_fallback(
    executor: ClientModelExecutor,
    user_id: Optional[str],
    module: str,
    exc: Exception,
) -> None:
    """通知用户客户端委托已降级；后台任务只记录日志。"""
    if not user_id:
        logger.warning(
            "Client delegation failed for module %s (no user to notify): %s",
            module,
            type(exc).__name__,
        )
        return
    await executor.notify_user(
        user_id,
        build_fallback_notice(exc),
        connection=getattr(exc, "connection", None),
    )
