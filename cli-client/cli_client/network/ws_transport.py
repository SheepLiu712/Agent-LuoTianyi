import asyncio
import base64
import json
import ssl
import threading
import time
from typing import Callable

import websockets

from ..utils.logger import get_logger
from ..utils.tls import create_default_ssl_context
from .event_types import (
    AgentMessage,
    WSEventType,
    WSMessage,
    build_event,
    normalize_agent_message,
    normalize_error_message,
    parse_server_message,
)

_CHAT_PLAYBACK = "chat_playback_v1"
WS_CLIENT_CAPABILITIES = ("negative_ack_v1", _CHAT_PLAYBACK)


def _skip_playback(payload: dict, pending: set[str]) -> bool:
    """CLI 只缓存音频。仅本连接收到音频且成功收齐时确认跳过自动播放。"""
    message_id = payload.get("uuid")
    if not isinstance(message_id, str) or not message_id.strip():
        return False
    if payload.get("audio"):
        pending.add(message_id)
    if payload.get("is_final_package") is not True or message_id not in pending:
        return False
    pending.remove(message_id)
    return payload.get("playback_required") is True and not payload.get("audio_error")


def normalize_server_ack(payload: dict) -> dict:
    """Normalize positive and negative ACK payloads, including legacy ACKs."""
    if payload.get("ok") is not False:
        return {"ok": True, "error": None, **payload}

    code = payload.get("code") if isinstance(payload.get("code"), str) else "REJECTED"
    retryable = payload.get("retryable") is True
    message = payload.get("message") if isinstance(payload.get("message"), str) else code
    return {
        "ok": False,
        "error": f"[{code}] {message}",
        "code": code,
        "retryable": retryable,
        "drop": not retryable,
    }


class WsTransport:
    READY_TIMEOUT_SECONDS = 8.0

    def __init__(
        self,
        base_url: str,
        username_getter: Callable[[], str | None],
        token_getter: Callable[[], str | None],
        verify_ssl: bool = True,
        heartbeat_interval: float = 10.0,
        llm_mode_getter: Callable[[], dict[str, bool]] | None = None,
    ):
        self.base_url = base_url.rstrip("/")
        self.username_getter = username_getter
        self.token_getter = token_getter
        self.verify_ssl = verify_ssl
        self.heartbeat_interval = heartbeat_interval
        self.llm_mode_getter = llm_mode_getter

        self._lock = threading.Lock()
        self._submit_lock = threading.Lock()
        self._ack_waiter: dict | None = None
        self._agent_message_listener: Callable[[AgentMessage], None] | None = None  # 收到的消息发送到哪里
        self._agent_state_listener: Callable[[bool], None] | None = None  # agent状态变化的监听器
        self._client_mode = {"types": []}  # 服务端当前客户端委托类型列表（随连接重置）
        self._system_message_listener: Callable[[str], None] | None = None
        self._llm_request_listener: Callable[..., object] | None = None
        self._llm_tasks: dict[str, asyncio.Task] = {}
        self._thread: threading.Thread | None = None
        self._loop: asyncio.AbstractEventLoop | None = None

        self.logger = get_logger(self.__class__.__name__)

        self._ws = None
        self._stop_event = threading.Event()
        self._ready_event = threading.Event()
        self._chat_ready_event = threading.Event()
        self.history_listener = None
        self.prepare_message = None
        self.confirm_message = None
        self._connected_event = threading.Event()
        self._auth_rejected_credentials: tuple[str | None, str | None] | None = None

    def set_base_url(self, base_url: str, verify_ssl: bool) -> None:
        """更新服务器地址，断开当前连接以便自动重连到新地址。"""
        self.base_url = base_url.rstrip("/")
        self.verify_ssl = verify_ssl
        # 断开当前 WS，_run() 循环会自动用新 base_url 重连
        self.stop()

    def start(self) -> None:
        if self._thread and self._thread.is_alive():
            return
        self._stop_event.clear()
        self._ready_event.clear()
        self._chat_ready_event.clear()
        self._connected_event.clear()
        self._thread = threading.Thread(target=self._thread_entry, daemon=True)
        self._thread.start()
        self.logger.debug("WebSocket thread started")

    def stop(self) -> None:
        self._stop_event.set()
        self._ready_event.clear()
        self._chat_ready_event.clear()
        self._connected_event.clear()
        self._notify_ack_failure(
            "WebSocket stopped",
            drop=True,
            code="TRANSPORT_STOPPED",
            retryable=False,
        )
        self.logger.debug("WebSocket disconnected")
        if self._loop and self._ws:
            try:
                asyncio.run_coroutine_threadsafe(self._ws.close(), self._loop)
            except Exception:
                pass

    def wait_until_ready(self, timeout: float) -> bool:
        """等待聊天绑定完成及首次摘要检查，鉴权成功本身还不表示可同步。"""
        return self._chat_ready_event.wait(timeout=max(0.0, timeout))

    def is_ready(self) -> bool:
        return self._ready_event.is_set()

    def set_agent_message_listener(
        self,
        agent_message_listener: Callable[[AgentMessage], None] | None,
        agent_state_listener: Callable[[bool], None] | None,
        system_message_listener: Callable[[str], None] | None = None,
        llm_request_listener: Callable[..., object] | None = None,
    ) -> None:
        with self._lock:
            self._agent_message_listener = agent_message_listener
            self._agent_state_listener = agent_state_listener
            self._system_message_listener = system_message_listener
            self._llm_request_listener = llm_request_listener

    def submit_user_text(
        self,
        text: str,
        is_proactive: bool = False,
        ack_timeout: float = 10.0,
        client_msg_id: str | None = None,
    ) -> dict:
        payload = {"message": text}
        if is_proactive:
            payload["is_proactive"] = True
        self._client_mode = self.llm_mode_getter() if self.llm_mode_getter else self._client_mode
        payload["llm_mode"] = dict(self._client_mode)
        return self._submit_user_event(
            WSEventType.USER_TEXT,
            payload=payload,
            ack_timeout=ack_timeout,
            client_msg_id=client_msg_id,
        )

    def submit_user_image(
        self,
        image_base64: str,
        mime_type: str,
        image_client_path: str | None = None,
        ack_timeout: float = 10.0,
        client_msg_id: str | None = None,
    ) -> dict:
        payload = {
            "image_base64": image_base64,
            "mime_type": mime_type,
        }
        if image_client_path:
            payload["image_client_path"] = image_client_path
        self._client_mode = self.llm_mode_getter() if self.llm_mode_getter else self._client_mode
        payload["llm_mode"] = dict(self._client_mode)
        return self._submit_user_event(
            WSEventType.USER_IMAGE,
            payload=payload,
            ack_timeout=ack_timeout,
            client_msg_id=client_msg_id,
        )

    def submit_user_voice(
        self,
        phase: str,
        upload_id: str,
        *,
        audio_chunk: bytes | None = None,
        chunk_index: int | None = None,
        byte_length: int | None = None,
        total_chunks: int | None = None,
        ack_timeout: float = 10.0,
    ) -> dict:
        """Submit one phase of the internal user voice upload protocol."""
        if phase not in {"begin", "chunk", "finalize", "abort"}:
            raise ValueError(f"unsupported voice upload phase: {phase}")
        payload = {"phase": phase, "upload_id": upload_id}
        if phase == "begin":
            if type(byte_length) is not int or byte_length <= 0 or byte_length > 1024 * 1024:
                raise ValueError("voice byte_length must be between 1 byte and 1 MiB")
            if type(total_chunks) is not int or not 1 <= total_chunks <= 32:
                raise ValueError("voice total_chunks must be between 1 and 32")
            payload.update(
                {
                    "mime_type": "audio/mp4",
                    "container": "m4a",
                    "codec": "aac_lc",
                    "byte_length": byte_length,
                    "total_chunks": total_chunks,
                }
            )
        elif phase == "chunk":
            if audio_chunk is None or chunk_index is None:
                raise ValueError("voice chunk requires audio_chunk and chunk_index")
            if not audio_chunk or len(audio_chunk) > 48 * 1024:
                raise ValueError("voice chunks must be between 1 byte and 48 KiB")
            if type(chunk_index) is not int or not 0 <= chunk_index < 32:
                raise ValueError("voice chunk_index must be between 0 and 31")
            payload.update(
                {
                    "chunk_index": chunk_index,
                    "audio_base64": base64.b64encode(audio_chunk).decode("ascii"),
                }
            )
        suffix = f":chunk:{chunk_index}" if phase == "chunk" else f":{phase}"
        return self._submit_user_event(
            WSEventType.USER_VOICE,
            payload=payload,
            ack_timeout=ack_timeout,
            client_msg_id=f"{upload_id}{suffix}",
        )

    def submit_voice_recording_started(self, recording_id: str, ack_timeout: float = 5.0) -> dict:
        return self._submit_user_event(
            WSEventType.USER_VOICE_RECORDING_STARTED,
            payload={"recording_id": recording_id},
            ack_timeout=ack_timeout,
            client_msg_id=f"{recording_id}:recording_started",
        )

    def submit_voice_recording_cancelled(self, recording_id: str, ack_timeout: float = 5.0) -> dict:
        return self._submit_user_event(
            WSEventType.USER_VOICE_RECORDING_CANCELLED,
            payload={"recording_id": recording_id},
            ack_timeout=ack_timeout,
            client_msg_id=f"{recording_id}:recording_cancelled",
        )

    def submit_typing_event(
        self, text_length: int, ack_timeout: float = 10.0, client_msg_id: str | None = None
    ) -> dict:
        return self._submit_user_event(
            WSEventType.USER_TYPING,
            payload={"text_length": text_length},
            ack_timeout=ack_timeout,
            client_msg_id=client_msg_id,
        )

    def submit_user_touch(
        self,
        touch_area: str | list,
        click_frequency: dict = None,
        touch_meta: dict = None,
        ack_timeout: float = 10.0,
        client_msg_id: str | None = None,
    ) -> dict:
        if isinstance(touch_area, str):
            payload = {"touch_area": touch_area}
        else:
            payload = {"touchArea": touch_area}
        if click_frequency:
            payload["click_frequency"] = click_frequency
        if touch_meta:
            payload.update(touch_meta)
        return self._submit_user_event(
            WSEventType.USER_TOUCH,
            payload=payload,
            ack_timeout=ack_timeout,
            client_msg_id=client_msg_id,
        )

    def submit_image_selecting(self, ack_timeout: float = 5.0) -> dict:
        """发送图片选择中的事件，服务端会延长等待时间。"""
        return self._submit_user_event(WSEventType.USER_IMAGE_SELECTING, payload={}, ack_timeout=ack_timeout)

    def submit_image_selecting_cancel(self, ack_timeout: float = 5.0) -> dict:
        """发送图片选择取消的事件，服务端重置等待时间。"""
        return self._submit_user_event(WSEventType.USER_IMAGE_SELECTING_CANCEL, payload={}, ack_timeout=ack_timeout)

    def _submit_user_event(
        self,
        event_type: WSEventType,
        payload: dict,
        ack_timeout: float,
        client_msg_id: str | None = None,
    ) -> dict:
        event = build_event(event_type, payload=payload, client_msg_id=client_msg_id)
        request_id = event.client_msg_id
        if self.prepare_message is not None:
            self.prepare_message(event)

        self.start()
        deadline = time.monotonic() + self.READY_TIMEOUT_SECONDS
        while not self._ready_event.is_set():
            if self._is_auth_rejected():
                return {
                    "ok": False,
                    "request_id": request_id,
                    "error": "WebSocket authentication rejected",
                    "code": "AUTH_REJECTED",
                    "retryable": False,
                    "drop": True,
                }
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            self._ready_event.wait(timeout=min(0.1, remaining))

        if not self._ready_event.is_set():
            return {
                "ok": False,
                "request_id": request_id,
                "error": "WebSocket auth timeout",
                "code": "NOT_READY",
                "retryable": True,
                "drop": False,
            }

        with self._submit_lock:
            waiter = {
                "request_id": request_id,
                "event": threading.Event(),
                "result": None,
            }
            with self._lock:
                self._ack_waiter = waiter
            self.logger.debug(f"Submitting event {event_type} with request_id {request_id}")
            if not self._send_event(event):
                with self._lock:
                    if self._ack_waiter is waiter:
                        self._ack_waiter = None
                return {
                    "ok": False,
                    "request_id": request_id,
                    "error": "Send failed",
                    "drop": False,
                }

            if not waiter["event"].wait(timeout=max(0.1, ack_timeout)):
                with self._lock:
                    if self._ack_waiter is waiter:
                        self._ack_waiter = None
                self.logger.error(f"ACK timeout for request_id {request_id} after {ack_timeout}s")
                return {
                    "ok": False,
                    "request_id": request_id,
                    "error": "Wait server ack timeout",
                    "drop": False,
                }

            result = waiter["result"] or {
                "ok": False,
                "request_id": request_id,
                "error": "Unknown ack state",
                "drop": True,
            }
            with self._lock:
                if self._ack_waiter is waiter:
                    self._ack_waiter = None
            if self.confirm_message is not None:
                self.confirm_message(event, result)
            return result

    def _send_event(self, event: WSMessage) -> bool:
        if not self._ready_event.is_set() or not self._loop:
            return False

        async def _send() -> None:
            if not self._ws:
                return
            event_dict = event.__dict__()
            await self._ws.send(json.dumps(event_dict, ensure_ascii=False))

        try:
            fut = asyncio.run_coroutine_threadsafe(_send(), self._loop)
            fut.result(timeout=1)
            return True
        except Exception as exc:
            self._notify_ack_failure(f"Send failed: {exc}")
            return False

    def _thread_entry(self) -> None:
        asyncio.run(self._run())

    async def _run(self) -> None:
        reconnect_delay = 2
        while not self._stop_event.is_set():
            self._loop = asyncio.get_running_loop()
            ws_url = self._build_ws_url(self.base_url)
            ssl_ctx = self._build_ssl_context(self.base_url)
            try:
                async with websockets.connect(ws_url, max_size=8 * 1024 * 1024, ssl=ssl_ctx) as ws:
                    self._ws = ws
                    self._client_mode = {"types": []}
                    self._connected_event.set()
                    self._ready_event.clear()
                    self._chat_ready_event.clear()

                    playback_feedback = await self._authenticate(ws)
                    if self._is_auth_rejected():
                        await ws.close()
                        return
                    recv_task = asyncio.create_task(self._recv_loop(ws, playback_feedback))
                    hb_task = asyncio.create_task(self._heartbeat_loop(ws))
                    reconnect_delay = 2
                    done, pending = await asyncio.wait(
                        [recv_task, hb_task],
                        return_when=asyncio.FIRST_COMPLETED,
                    )
                    self.logger.debug("WebSocket connection task completed, cancelling pending tasks...")
                    for task in pending:
                        task.cancel()
                    for task in done:
                        exc = task.exception()
                        if exc:
                            self.logger.error(f"WebSocket inner task exited with error: {exc}")
            except Exception as e:
                self.logger.error(f"WebSocket connection error: {e}")
                self._notify_ack_failure(
                    "WebSocket disconnected",
                    drop=False,
                    code="DISCONNECTED",
                    retryable=True,
                )
                self.logger.debug("WebSocket connection closed, retrying...")
                await asyncio.sleep(reconnect_delay)
                reconnect_delay = min(reconnect_delay * 2, 30)  # 指数退避，最大30秒
            finally:
                tasks = tuple(self._llm_tasks.values())
                for task in tasks:
                    task.cancel()
                await asyncio.gather(*tasks, return_exceptions=True)
                self._llm_tasks.clear()
                self._ws = None
                self._connected_event.clear()
                self._ready_event.clear()
                self._chat_ready_event.clear()

    async def _authenticate(self, ws) -> bool:
        """返回当前连接是否已双向协商播放回执。"""
        # 服务端首次会发 system_ready；如未发也继续鉴权流程
        self.logger.debug("Waiting for WebSocket auth response...")
        try:
            raw = await asyncio.wait_for(ws.recv(), timeout=5)
            msg = parse_server_message(raw)
            if msg and msg.event_type == WSEventType.AUTH_OK:
                self._auth_rejected_credentials = None
                self._ready_event.set()
                return False
            if msg and msg.event_type == WSEventType.AUTH_ERROR:
                self._mark_auth_rejected()
                error_msg = normalize_error_message(msg)
                self._emit_system_message(f"[{error_msg.code}] {error_msg.message}")
                return False
        except Exception as e:
            self.logger.error(f"Error occurred while waiting for auth response: {e}")
            pass

        username = self.username_getter()
        token = self.token_getter()
        if not username or not token:
            self.logger.error("WebSocket auth failed: missing username or token")
            self._mark_auth_rejected()
            return False

        auth_event = build_event(
            WSEventType.USER_AUTH,
            payload={
                "username": username,
                "token": token,
                "capabilities": list(WS_CLIENT_CAPABILITIES),
            },
        )
        await ws.send(json.dumps(auth_event.__dict__(), ensure_ascii=False))

        # 等待 auth_ok
        for _ in range(10):
            raw = await ws.recv()
            msg = parse_server_message(raw)
            if not msg:
                continue
            if msg.event_type == WSEventType.AUTH_OK:
                self.logger.debug("WebSocket auth successful")
                self._auth_rejected_credentials = None
                self._ready_event.set()
                capabilities = msg.payload.get("capabilities")
                return isinstance(capabilities, list) and _CHAT_PLAYBACK in capabilities
            if msg.event_type == WSEventType.AUTH_ERROR:
                self._mark_auth_rejected()
                self.logger.error(f"WebSocket auth failed: {msg.payload.get('message')}")
                error_msg = normalize_error_message(msg)
                self._emit_system_message(f"[{error_msg.code}] {error_msg.message}")
                return False
            if msg.event_type == WSEventType.SERVER_ERROR:
                self.logger.error(f"WebSocket auth failed: {msg.payload.get('message')}")
                error_msg = normalize_error_message(msg)
                self._emit_system_message(f"[{error_msg.code}] {error_msg.message}")
                return False
        return False

    async def _recv_loop(self, ws, playback_feedback: bool) -> None:
        pending_audio: set[str] = set()
        while not self._stop_event.is_set():
            raw = await ws.recv()
            msg = parse_server_message(raw)
            if not msg:
                continue
            event_type = msg.event_type

            if event_type in {WSEventType.CHAT_READY, WSEventType.HISTORY_CHANGED, WSEventType.MESSAGE_COMMITTED}:
                if self.history_listener is not None:
                    await asyncio.to_thread(self.history_listener, event_type.value, msg.payload)
                if event_type == WSEventType.CHAT_READY:
                    self._chat_ready_event.set()
                continue

            if event_type == WSEventType.MESSAGE_PROCESSING_FAILED:
                self._emit_system_message(f"消息已保存，角色处理失败：{msg.payload.get('message_uuid', '')}")
                continue

            if event_type == WSEventType.SERVER_ACK:
                self.logger.debug(f"Received ack for request_id {msg.reply_to}")
                ack = normalize_server_ack(msg.payload)
                self._complete_ack_waiter(
                    ok=ack["ok"],
                    error=ack["error"],
                    reply_to=msg.reply_to,
                    drop=ack.get("drop"),
                    code=ack.get("code"),
                    retryable=ack.get("retryable"),
                    payload=msg.payload,
                )
                continue

            if event_type == WSEventType.AGENT_MESSAGE:
                agent_msg = normalize_agent_message(msg)
                self._emit_agent_message(agent_msg)
                if playback_feedback and _skip_playback(msg.payload, pending_audio):
                    await ws.send(json.dumps({"type": "playback.skipped", "payload": {"message_id": agent_msg.uuid}}))
                continue

            if event_type == WSEventType.HB_PONG:
                continue

            if event_type == WSEventType.LLM_REQUEST:
                request_id = msg.payload.get("request_id")
                if request_id in self._llm_tasks:
                    raise ValueError("重复的模型委托请求")
                task = asyncio.create_task(self._handle_llm_request(ws, msg.payload))
                self._llm_tasks[request_id] = task
                continue

            if event_type == WSEventType.LLM_CANCEL:
                task = self._llm_tasks.get(msg.payload.get("request_id"))
                if task is not None:
                    task.cancel()
                continue

            if event_type == WSEventType.AGENT_STATE_CHANGED:
                state = msg.payload.get("state", "waiting")
                self._emit_agent_state(state)
                continue

            if event_type in (WSEventType.SERVER_ERROR, WSEventType.AUTH_ERROR):
                error_msg = normalize_error_message(msg)
                is_auth_rejection = event_type == WSEventType.AUTH_ERROR
                if is_auth_rejection:
                    self._mark_auth_rejected()
                    self._ready_event.clear()
                    self._chat_ready_event.clear()
                consumed = self._complete_ack_waiter(
                    ok=False,
                    error=f"[{error_msg.code}] {error_msg.message}",
                    reply_to=error_msg.reply_to,
                    drop=True if is_auth_rejection else None,
                    code="AUTH_REJECTED" if is_auth_rejection else None,
                    retryable=False if is_auth_rejection else None,
                )
                if not consumed:
                    self._emit_system_message(f"[{error_msg.code}] {error_msg.message}")
        self.logger.debug("WebSocket receive loop exited")

    async def _handle_llm_request(self, ws, payload: dict) -> None:
        if self._llm_request_listener is None:
            return
        sequence = 0

        async def on_delta(text):
            nonlocal sequence
            event = build_event(
                WSEventType.LLM_RESPONSE,
                payload={
                    "request_id": payload.get("request_id"),
                    "sequence": sequence,
                    "delta": text,
                },
            )
            await ws.send(json.dumps(event.__dict__(), ensure_ascii=False))
            sequence += 1

        try:
            result = (
                self._llm_request_listener(payload, on_delta=on_delta)
                if payload.get("stream") is True
                else self._llm_request_listener(payload)
            )
            if asyncio.iscoroutine(result):
                result = await result
            if result:
                if payload.get("stream") is True:
                    result = {**result, "sequence": sequence, "done": True}
                event = build_event(WSEventType.LLM_RESPONSE, payload=result)
                await ws.send(json.dumps(event.__dict__(), ensure_ascii=False))
        except Exception as exc:
            self.logger.error(f"Client LLM request handler failed: {exc}")
            try:
                event = build_event(
                    WSEventType.LLM_RESPONSE,
                    payload={
                        "request_id": payload.get("request_id"),
                        "error": str(exc),
                    },
                )
                await ws.send(json.dumps(event.__dict__(), ensure_ascii=False))
            except Exception as response_exc:
                self.logger.error(f"Failed to send client LLM error response: {response_exc}")

        finally:
            self._llm_tasks.pop(payload.get("request_id"), None)

    async def _heartbeat_loop(self, ws) -> None:
        ping_id = 0
        while not self._stop_event.is_set():
            if self._ready_event.is_set():
                ping_id += 1
                hb_event = build_event(WSEventType.HB_PING, payload={"ping_id": ping_id})
                await ws.send(json.dumps(hb_event.__dict__(), ensure_ascii=False))
            await asyncio.sleep(self.heartbeat_interval)
        self.logger.debug("WebSocket heartbeat loop exited")

    def _complete_ack_waiter(
        self,
        ok: bool,
        error: str | None,
        reply_to: str | None,
        *,
        drop: bool | None = None,
        code: str | None = None,
        retryable: bool | None = None,
        payload: dict | None = None,
    ) -> bool:
        with self._lock:
            waiter = self._ack_waiter
            if not waiter:
                self.logger.debug(f"ACK arrived but no waiter found. reply_to={reply_to}, error={error}")
                return False

            expected = waiter.get("request_id")
            if reply_to and expected and reply_to != expected:
                self.logger.warning(f"ACK request_id mismatch: reply_to={reply_to}, expected={expected}")
                return False

            waiter["result"] = {
                "ok": ok,
                "request_id": expected,
                "error": error,
            }
            if drop is not None:
                waiter["result"]["drop"] = drop
            if code is not None:
                waiter["result"]["code"] = code
            if retryable is not None:
                waiter["result"]["retryable"] = retryable
            if ok and payload:
                waiter["result"].update(payload)
            waiter["event"].set()
            self.logger.debug(f"ACK waiter completed for request_id {expected}")
            return True

    def _notify_ack_failure(
        self,
        error_text: str,
        *,
        drop: bool = False,
        code: str = "DISCONNECTED",
        retryable: bool = True,
    ) -> None:
        with self._lock:
            waiter = self._ack_waiter
            if not waiter:
                return
            waiter["result"] = {
                "ok": False,
                "request_id": waiter.get("request_id"),
                "error": error_text,
                "drop": drop,
                "code": code,
                "retryable": retryable,
            }
            waiter["event"].set()

    def _mark_auth_rejected(self) -> None:
        self._auth_rejected_credentials = (
            self.username_getter(),
            self.token_getter(),
        )

    def _is_auth_rejected(self) -> bool:
        rejected = self._auth_rejected_credentials
        if rejected is None:
            return False
        current = (self.username_getter(), self.token_getter())
        if current != rejected:
            self._auth_rejected_credentials = None
            return False
        return True

    def _emit_agent_message(self, agent_msg: AgentMessage) -> None:
        if not self._agent_message_listener:
            return
        try:
            self._agent_message_listener(agent_msg)
        except Exception:
            pass

    def _emit_agent_state(self, state_msg: str) -> None:
        self.logger.debug(f"Agent state changed: {state_msg}")
        if not self._agent_state_listener:
            return
        try:
            self._agent_state_listener(state_msg)
        except Exception:
            pass

    def _emit_system_message(self, text: str) -> None:
        if not self._system_message_listener:
            return
        try:
            self._system_message_listener(text)
        except Exception:
            pass

    @staticmethod
    def _build_ws_url(base_url: str) -> str:
        if base_url.startswith("https://"):
            return "wss://" + base_url[len("https://") :].rstrip("/") + "/chat_ws"
        if base_url.startswith("http://"):
            return "ws://" + base_url[len("http://") :].rstrip("/") + "/chat_ws"
        raise ValueError("base_url must start with http:// or https://")

    def _build_ssl_context(self, base_url: str):
        if not base_url.startswith("https://"):
            return None
        ctx = create_default_ssl_context()
        # Improve compatibility with some tunneling endpoints in this project runtime.
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        return ctx
