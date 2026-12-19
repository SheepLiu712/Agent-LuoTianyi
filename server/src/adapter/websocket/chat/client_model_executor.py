"""
ClientLLMExecutor
-----------------
将单个 LLM 调用按客户端模型类型转发给在线客户端执行，客户端使用用户自己
输入的 api-key 直接调用云端 OpenAI 兼容接口，服务端全程不接触用户的 key。

当模块未配置委托类型、客户端未启用该类型或客户端离线时，
delegate() 返回 None，由调用方（LLMModule/VLMModule）直接使用服务端接口。
委托执行失败时不回退，直接抛错，由调用方通知用户。
"""

from __future__ import annotations

import asyncio
import time
import uuid
from typing import Any, Dict, Optional

from src.infrastructure.models.client_execution import (
    ClientLLMError,
    ClientLLMExecutionError,
    ClientLLMTimeout,
    ClientLLMUnavailable,
    _looks_like_key_error,
    build_fallback_notice,
    notify_fallback,
    stream_response_error,
)
from src.utils.logger import get_logger

from ._protocol_translate import encode_event

__all__ = [
    "ClientLLMError",
    "ClientLLMExecutionError",
    "ClientLLMExecutor",
    "ClientLLMTimeout",
    "ClientLLMUnavailable",
    "_looks_like_key_error",
    "build_fallback_notice",
    "notify_fallback",
]


class ClientLLMExecutor:
    """服务端单例：向用户的客户端转发 LLM 请求并等待响应。"""

    def __init__(self, timeout_seconds: float = 120.0):
        self.timeout_seconds = float(timeout_seconds)
        self.logger = get_logger(__name__)
        self._lookup_connection: Any = None
        # request_id -> (user_id, asyncio.Future, 发起请求的连接)
        self._pending: Dict[str, tuple[str, asyncio.Future, Any]] = {}
        self._streams: dict[str, asyncio.Queue] = {}
        # user_id -> 最近一次处理该用户请求的连接（用于把失败通知发回正确的客户端）
        self._user_connections: Dict[str, Any] = {}

    def bind(self, lookup_connection: Any) -> None:
        """绑定在线连接查询器，用于按 user_id 找到客户端连接。"""
        self._lookup_connection = lookup_connection

    def _get_live_connection(self, user_id: Optional[str]):
        """返回该用户 Adapter 连接的内部输出端口；没有则返回 None。"""
        if not user_id or self._lookup_connection is None:
            return None
        return self._lookup_connection(user_id)

    def clear_user(self, user_id: Optional[str], ws_connection: Any = None) -> None:
        """用户断开连接时失败其挂起的请求；仅当断开的是发起请求的连接时才执行。"""
        if not user_id:
            return
        for request_id in [
            rid
            for rid, (uid, _fut, owner) in self._pending.items()
            if uid == user_id and (ws_connection is None or owner is ws_connection)
        ]:
            _, fut, _owner = self._pending.pop(request_id)
            if not fut.done():
                fut.set_exception(ClientLLMUnavailable("client disconnected", code="DISCONNECTED"))
        if ws_connection is None or self._user_connections.get(user_id) is ws_connection:
            self._user_connections.pop(user_id, None)

    async def notify_user(self, user_id: str, message: str, connection: Any = None) -> None:
        """向发起请求的连接发送错误通知；未指定时回退到最近请求的连接；未知则跳过。"""
        ws_connection = connection if connection is not None else self._user_connections.get(user_id)
        if ws_connection is None:
            return
        try:
            await ws_connection.send(encode_event("error", {"code": "LLM_CLIENT_ERROR", "message": message}))
        except Exception as exc:
            self.logger.warning("客户端模型错误通知发送失败 type=%s", type(exc).__name__)

    async def delegate(
        self,
        user_id: Optional[str],
        *,
        module: str,
        model_type: str,
        prompt: str | list[dict[str, str]],
        params: Optional[Dict[str, Any]],
        model_kind: str = "llm",
        enable_thinking: bool = False,
        use_json: bool = False,
        image_base64: Optional[str] = None,
        stream: bool = False,
        on_delta=None,
    ) -> Optional[Dict[str, Any]]:
        """按客户端模型类型向用户客户端转发请求并等待响应。

        未配置委托类型、客户端未启用该类型或客户端离线时返回 None，调用方
        应使用服务端接口直连。返回成功时与 LLMAPIInterface.generate_response
        相同结构：{"content", "usage", "response_time_s"}。执行失败抛错，不回退。
        """
        normalized_kind = str(model_kind or "").strip().lower()
        if normalized_kind not in {"llm", "vlm"}:
            raise ValueError(f"unsupported client model kind: {model_kind}")
        ws_connection, prompt = await self._prepare_request(
            user_id, model_type, stream, prompt, normalized_kind, image_base64
        )
        if ws_connection is None:
            return None
        self._user_connections[user_id] = ws_connection

        request_id = f"llm-{uuid.uuid4().hex[:16]}"
        loop = asyncio.get_running_loop()
        future: asyncio.Future = loop.create_future()
        self._pending[request_id] = (user_id, future, ws_connection)
        if stream:
            self._streams[request_id] = asyncio.Queue(maxsize=256)

        payload: Dict[str, Any] = {
            "request_id": request_id,
            "module": module,
            "type": model_type,
            "model_kind": normalized_kind,
            ("prompt" if isinstance(prompt, str) else "messages"): prompt,
            "params": dict(params or {}),
            "enable_thinking": bool(enable_thinking),
            "use_json": bool(use_json),
        }
        if stream:
            payload["stream"] = True
        if image_base64:
            payload["image_base64"] = image_base64

        event = encode_event("llm_request", payload)

        started = time.perf_counter()
        result = await self._exchange(user_id, ws_connection, request_id, event, future, stream, on_delta)
        if isinstance(result, dict) and result.get("error"):
            raise ClientLLMError(str(result["error"]), connection=ws_connection)

        content = (result or {}).get("content")
        if content is None:
            raise ClientLLMError(
                f"llm_response {request_id} missing content",
                connection=ws_connection,
            )

        return {
            "content": str(content),
            "usage": (result or {}).get("usage"),
            "response_time_s": (time.perf_counter() - started),
        }

    async def _exchange(self, user_id, ws_connection, request_id, event, future, stream, on_delta):
        try:
            await self._send_request(ws_connection, request_id, event, future)
            waiter = self._consume_stream(request_id, future, on_delta) if stream else future
            return await asyncio.wait_for(waiter, timeout=self.timeout_seconds)
        except asyncio.TimeoutError:
            self._pending.pop(request_id, None)
            error = ClientLLMTimeout("等待客户端响应超时", connection=ws_connection, code="TIMEOUT")
            if stream:
                await self._notify_stream_error(user_id, ws_connection, error)
            raise error from None
        except ClientLLMExecutionError as error:
            if stream:
                await self._notify_stream_error(user_id, ws_connection, error)
            raise
        finally:
            self._pending.pop(request_id, None)
            self._streams.pop(request_id, None)
            if stream and not future.done():
                future.cancel()
                try:
                    await ws_connection.send(encode_event("llm_cancel", {"request_id": request_id}))
                except Exception as exc:
                    self.logger.warning("取消委托通知发送失败 type=%s", type(exc).__name__)

    async def _notify_stream_error(self, user_id, connection, error):
        reason = "客户端连接已断开" if error.code == "DISCONNECTED" else str(error)
        await self.notify_user(user_id, f"客户端模型调用失败（{reason}）。本轮未改用服务端模型。", connection)

    async def _prepare_request(self, user_id, model_type, stream, prompt, normalized_kind, image_base64):
        try:
            ws_connection = self._delegation_connection(user_id, model_type, stream)
            if ws_connection is None:
                return None, prompt
            if isinstance(prompt, list):
                if normalized_kind != "llm" or image_base64:
                    raise ValueError("多消息委托仅支持文本模型")
                if ws_connection.client_mode.get("messages") is not True:
                    prompt = self._legacy_prompt(ws_connection, model_type, stream, prompt)
        except ClientLLMError as error:
            if stream:
                await self.notify_user(user_id, f"{error}或关闭对应模型代执行", connection=error.connection)
            raise
        return ws_connection, prompt

    @staticmethod
    def _legacy_prompt(connection, model_type, stream, messages) -> str:
        # 旧客户端将 prompt 作为单条 system 发送。不能提升其他角色的权限。
        if stream and model_type == "main_chat" and messages and all(m["role"] == "system" for m in messages):
            return "\n\n".join(m["content"] for m in messages)
        raise ClientLLMError(
            "客户端版本不支持多消息模型委托，请更新客户端", code="MESSAGES_UNSUPPORTED", connection=connection
        )

    def _delegation_connection(self, user_id, model_type, stream):
        if not model_type:
            return None
        connection = self._get_live_connection(user_id)
        if connection is None:
            return None
        mode = getattr(connection, "client_mode", None) or {}
        if model_type not in (mode.get("types") or []):
            return None
        if stream and mode.get("stream") is not True:
            raise ClientLLMError(
                "客户端版本不支持流式模型委托，请更新客户端", code="STREAM_UNSUPPORTED", connection=connection
            )
        return connection

    async def _consume_stream(self, request_id, future, on_delta):
        queue = self._streams[request_id]
        sequence, parts = 0, []
        while True:
            receive = asyncio.create_task(queue.get())
            try:
                done, _ = await asyncio.wait((receive, future), return_when=asyncio.FIRST_COMPLETED)
                if future in done:
                    return future.result()
                packet = receive.result()
            finally:
                receive.cancel()
                await asyncio.gather(receive, return_exceptions=True)
            if packet.get("error"):
                raise stream_response_error(packet["error"], packet.get("status"))
            if type(packet.get("sequence")) is not int or packet["sequence"] != sequence:
                raise ClientLLMError("客户端模型流分片序号不连续", code="SEQUENCE")
            sequence += 1
            if packet.get("done") is True:
                if packet.get("content") != "".join(parts):
                    raise ClientLLMError("客户端模型流完整文本与分片不一致", code="CONTENT_MISMATCH")
                future.set_result(packet)
                return packet
            delta = packet.get("delta")
            if not isinstance(delta, str) or not delta:
                raise ClientLLMError("客户端模型流包含无效分片", code="INVALID_DELTA")
            parts.append(delta)
            if on_delta is not None:
                await on_delta(delta)

    async def _send_request(self, ws_connection, request_id, event, future) -> None:
        try:
            await ws_connection.send(event)
        except BaseException as exc:
            self._pending.pop(request_id, None)
            future.cancel()
            if isinstance(exc, asyncio.CancelledError):
                raise
            raise ClientLLMUnavailable(
                "客户端连接发送失败",
                code="SEND_FAILED",
                connection=ws_connection,
            ) from exc

    def on_llm_response(self, payload: Optional[Dict[str, Any]], *, connection=None) -> None:
        """由 WS 收包循环调用，按 request_id 解析挂起的请求。"""
        if not isinstance(payload, dict):
            return
        request_id = payload.get("request_id")
        if not request_id:
            self.logger.warning("llm_response missing request_id")
            return
        pending = self._pending.get(request_id)
        if pending is None:
            self.logger.debug(f"llm_response for unknown request_id: {request_id}")
            return
        _, future, _owner = pending
        if connection is not None and _owner is not connection:
            return
        if future.done():
            return
        queue = self._streams.get(request_id)
        if queue is not None:
            try:
                queue.put_nowait(payload)
            except asyncio.QueueFull:
                future.set_exception(ClientLLMError("客户端模型流缓冲区已满", code="BUFFER_FULL", connection=_owner))
            return
        future.set_result(payload)
