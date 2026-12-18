import base64
import datetime
import json
import os
import queue
import re
import threading
import time
import uuid
from collections import deque
from dataclasses import dataclass, field
from typing import Callable, TYPE_CHECKING

from ..delivery_policy import (
    MAX_DURABLE_MESSAGE_AGE_SECONDS,
    can_retry_durable_message,
    delivery_uncertain_result,
    get_send_retry_delay_seconds,
    is_durable_send_kind,
)
from ..live2d import Live2dModel
from ..network.event_types import AgentMessage, is_audio_terminal
from ..utils.image_encoding import prepare_image_payload
from ..utils import llm_key_storage
from ..utils.llm_client import (
    build_chat_completions_payload,
    call_llm_api_async,
)
from ..utils.logger import get_logger
from .multi_media_stream import MultiMediaStream

if TYPE_CHECKING:
    from ..network.network_client import NetworkClient

@dataclass
class OutgoingMessage:
    local_id: str
    client_msg_id: str
    kind: str
    payload: dict
    done_event: threading.Event
    result: dict | None = None
    retry_attempt: int = 0
    enqueued_monotonic: float = field(default_factory=time.monotonic)


@dataclass
class PreparedAgentMessage:
    response: AgentMessage
    audio_saved: bool = False


class MessageProcessor:
    _playing_uuid: str | None = None
    _playback_failed = False
    server_audio_started: Callable[[], None] | None = None
    def __init__(self,
                network_client: "NetworkClient",
                ):
        self.server_audio_started = None
        self.network_client = network_client
        self._event_queue: queue.Queue = queue.Queue() # 收到的WS消息会被放入这个队列，等待处理线程处理
        self._playback_queue: queue.Queue = queue.Queue() # 已完成音频聚合/落盘、等待展示和播放的消息
        self._send_queue: deque[OutgoingMessage] = deque() # 需要发送的消息会被放入这个队列
        self._send_cond = threading.Condition() # 发送线程会等待这个条件变量，直到有消息需要发送
        self._listener_thread = threading.Thread(target=self._listen_ws_events, daemon=True) # 收包、聚合和落盘线程
        self._playback_thread = threading.Thread(target=self._process_playback_events, daemon=True) # 串行展示和播放线程
        self._sender_thread = threading.Thread(target=self._send_loop, daemon=True) # 处理发送消息的线程
        self.model: Live2dModel | None = None # Live2D模型实例，用于根据消息中的表情指令更新模型表情
        self.response_signal: Callable[[str, str], None] | None = None # 为ui增加一条回复信息
        self.system_message_signal: Callable[[str], None] | None = None # 为 UI 增加系统提示
        self.update_bubble_signal: Callable[[str, str], None] | None = None # 更新气泡信息
        self.agent_thinking_signal: Callable[[bool], None] | None = None # 显示agent正在思考的状态
        self.local_tts_state_signal: Callable[[str, str], None] | None = None # 本地TTS状态变化的回调信号，参数为事件类型（start/finish）和对应的conv_uuid
        self.expression_signal: Callable[[str], None] | None = None # Live2D表情更新信号

        self._reply_counter = 0
        self._running = True
        self._last_typing_time = None
        self._audio_buffers: dict[str, bytearray] = {}

        self.multimedia_stream: MultiMediaStream | None = MultiMediaStream()
        self.multimedia_stream.set_local_playback_state_callback(self._on_local_tts_state)

        self.logger = get_logger("MessageProcessor")

        # 设置消息处理器发送消息的网络客户端接口，以及将消息处理器接收消息的函数传入网络客户端，以便网络客户端能将WS消息传入消息处理器
        network_client.network_set_message_listener(
            self.feed_agent_msg,
            self.change_agent_state,
            self.feed_system_message,
            self.process_llm_request,
            self.get_llm_mode,
        )
        self.send_text_func:Callable[..., dict] = network_client.send_chat
        self.send_image_func:Callable[..., dict] = network_client.send_image
        self.send_typing_func:Callable[..., dict] = network_client.send_typing
        self.send_touch_func:Callable[..., dict] = network_client.send_touch
        self.send_image_selecting_func:Callable = network_client.send_image_selecting
        self.send_image_selecting_cancel_func:Callable = network_client.send_image_selecting_cancel
        self.date_detected_signal: Callable[[dict], None] | None = None  # 检测到重要日期的信号
        self.start()

    def start(self):
        self._listener_thread.start()
        self._playback_thread.start()
        self._sender_thread.start()
        self.multimedia_stream.start()

    def send_typing_event(self, text_length):
        # 1. 如果队列中有未发送的消息，不发送输入状态事件，避免过于频繁
        with self._send_cond:
            if self._send_queue:
                return
        # 2. 如果上次发送输入状态事件的时间距离现在不足0.25秒，也不发送，避免过于频繁
        if self._last_typing_time and time.time() - self._last_typing_time < 0.25 and text_length > 0:
            return
        # 3. 发送输入状态事件
        self._last_typing_time = time.time()
        local_id = self._next_local_id("typing")
        item = OutgoingMessage(
            local_id=local_id,
            client_msg_id=self._next_client_msg_id(),
            kind="typing",
            payload={"text_length": text_length},
            done_event=threading.Event(),
        )
        with self._send_cond:
            self._send_queue.append(item)
            self._send_cond.notify()

    def send_text(self, text: str):
        local_id = self._next_local_id("txt")
        item = OutgoingMessage(
            local_id=local_id,
            client_msg_id=self._next_client_msg_id(),
            kind="text",
            payload={"text": text},
            done_event=threading.Event(),
        )
        with self._send_cond:
            self._send_queue.append(item)
            self._send_cond.notify()
        return local_id

    def send_proactive_text(self, text: str):
        """发送不会被保存到数据库的系统主动消息（如日期提醒），由AI响应但不记录为用户发言。"""
        local_id = self._next_local_id("proactive")
        item = OutgoingMessage(
            local_id=local_id,
            client_msg_id=self._next_client_msg_id(),
            kind="proactive",
            payload={"text": text},
            done_event=threading.Event(),
        )
        with self._send_cond:
            self._send_queue.append(item)
            self._send_cond.notify()
        return local_id

    def send_image(self, image_path: str, *, prepared: dict | None = None):
        if prepared is None:
            prepared = self._prepare_image_payload(image_path)
        if not prepared.get("ok", False):
            return

        local_id = self._next_local_id("img")
        item = OutgoingMessage(
            local_id=local_id,
            client_msg_id=self._next_client_msg_id(),
            kind="image",
            payload={
                "image_base64": prepared["image_base64"],
                "mime_type": prepared["mime_type"],
                "image_client_path": prepared["image_client_path"],
            },
            done_event=threading.Event(),
        )
        with self._send_cond:
            self._send_queue.append(item)
            self._send_cond.notify()
        return local_id

    def send_touch(self, touch_area: str | list, click_frequency: dict = None, touch_meta: dict = None):
        if self.is_server_audio_active():
            return None
        local_id = self._next_local_id("touch")
        if isinstance(touch_area, str):
            payload = {"touch_area": touch_area}
        else:
            payload = {"touchArea": touch_area}
        if click_frequency:
            payload["click_frequency"] = click_frequency
        if touch_meta:
            payload.update(touch_meta)
        item = OutgoingMessage(
            local_id=local_id,
            client_msg_id=self._next_client_msg_id(),
            kind="touch",
            payload=payload,
            done_event=threading.Event(),
        )
        with self._send_cond:
            self._send_queue.append(item)
            self._send_cond.notify()
        return local_id

    def is_server_audio_active(self) -> bool:
        return bool(self.multimedia_stream and self.multimedia_stream.is_server_audio_active())

    def send_image_selecting_start(self):
        """发送图片选择开始事件。"""
        self.send_image_selecting_func()

    def send_image_selecting_cancel(self):
        """发送图片选择取消事件。"""
        self.send_image_selecting_cancel_func()

    def play_local_tts_by_uuid(self, conv_uuid: str) -> bool:
        if not conv_uuid or not self.multimedia_stream:
            return False
        if not self._is_safe_uuid(conv_uuid):
            self.logger.error(f"Unsafe uuid for local tts: {conv_uuid}")
            return False

        lookup = getattr(self.network_client, "cached_reply", None)
        if lookup is not None:
            reply = lookup(conv_uuid)
            if reply is None or reply[1] is None:
                return False
            wav_path = str(reply[1])
        else:
            wav_path = os.path.join(os.getcwd(), "temp", "tts_output", f"{conv_uuid}.wav")
        if not os.path.exists(wav_path):
            return False
        # WAV header is typically 44 bytes; smaller/equal indicates no usable audio payload.
        if os.path.getsize(wav_path) <= 44:
            return False
        return self.multimedia_stream.feed_local_wav(wav_path, conv_uuid=conv_uuid)

    def stop_local_tts(self) -> bool:
        if not self.multimedia_stream:
            return False
        return self.multimedia_stream.stop_local_wav()

    def set_playback_volume(self, percent: int):
        if not self.multimedia_stream:
            return
        self.multimedia_stream.set_volume_percent(percent)

    def process_transport_message(self, response: AgentMessage, audio_saved: bool = False): # 展示和播放消息
        display_in_chat = getattr(response, "display_in_chat", True)
        # 旧连接可能在尾包前断开。换句时不能把新音频当作旧流的 PCM 续片。
        if self._playing_uuid is not None and self._playing_uuid != response.uuid:
            self.multimedia_stream.finish_one_sentense()
            self._playback_failed = False
        self._playing_uuid = response.uuid
        try:
            if display_in_chat and response.text:
                self.response_signal(response.uuid, response.text)

            if response.expression and self.expression_signal:
                self.expression_signal(response.expression)

            if response.audio:
                self.multimedia_stream.feed(response.audio)

            if is_audio_terminal(response):
                if display_in_chat and audio_saved and self.update_bubble_signal:
                    # 通知UI对应的气泡有本地音频可播放
                    try:
                        self.update_bubble_signal(response.uuid, "has_audio")
                    except Exception as exc:
                        self.logger.error(f"Failed to emit update_bubble_signal for audio (uuid={response.uuid}): {exc}")
        except Exception:
            self._playback_failed = True
            raise
        finally:
            if is_audio_terminal(response):
                completed = False
                try:
                    completed = self.multimedia_stream.finish_one_sentense() and not self._playback_failed
                finally:
                    self._playing_uuid = None
                    self._playback_failed = False
                    if response.report_playback:
                        response.report_playback(bool(completed))

    def _prepare_agent_message(self, response: AgentMessage) -> PreparedAgentMessage:
        """在收包线程中聚合并落盘，不等待该句话展示或播放。"""
        if getattr(response, "is_ephemeral", False):
            # 触摸快速反射不会进入聊天历史，也没有消息气泡可供回放；只做实时播放。
            self._audio_buffers.pop(response.uuid, None)
            return PreparedAgentMessage(response=response, audio_saved=False)

        audio_buffer = self._audio_buffers.setdefault(response.uuid, bytearray())
        if response.audio:
            try:
                audio_buffer.extend(base64.b64decode(response.audio))
            except Exception as exc:
                self.logger.error(f"Failed to decode audio chunk (uuid={response.uuid}): {exc}")

        audio_saved = False
        if is_audio_terminal(response):
            completed_audio = self._audio_buffers.pop(response.uuid, bytearray())
            if response.audio_error:
                self.logger.warning(
                    f"Audio stream ended with error (uuid={response.uuid}, code={response.error_code or 'UNKNOWN'})"
                )
            elif completed_audio:
                try:
                    audio_saved = bool(self._save_audio_to_temp(completed_audio, response.uuid, ".wav"))
                except Exception:
                    # 缓存写入失败不能丢弃播放尾包。
                    self.logger.exception(f"缓存音频失败 (uuid={response.uuid})")

        return PreparedAgentMessage(response=response, audio_saved=audio_saved)

    def _send_loop(self):
        while self._running:
            with self._send_cond:
                while self._running and not self._send_queue:
                    self._send_cond.wait(timeout=0.5)
                if not self._running:
                    return
                item = self._send_queue[0]

            durable = is_durable_send_kind(item.kind)
            if durable and time.monotonic() - item.enqueued_monotonic >= MAX_DURABLE_MESSAGE_AGE_SECONDS:
                self._fail_delivery_uncertain(item, "message exceeded the automatic delivery window")
                continue

            if durable:
                self.update_bubble_signal(item.local_id, "waiting")
            ack = self._send_one(item)
            if ack.get("ok", False):
                with self._send_cond:
                    if self._send_queue and self._send_queue[0] is item:
                        self._send_queue.popleft()
                item.result = ack
                item.done_event.set()
                if durable:
                    if ack.get("message_uuid"):
                        self.update_bubble_signal(item.local_id, "identity:" + ack["message_uuid"])
                    self.update_bubble_signal(item.local_id, "submitted")
                continue

            error_text = str(ack.get("error") or "")
            self.logger.error(f"Failed to send message (local_id={item.local_id}): {error_text}")
            if not durable:
                with self._send_cond:
                    if self._send_queue and self._send_queue[0] is item:
                        self._send_queue.popleft()
                item.result = ack
                item.done_event.set()
                self.logger.debug(
                    f"Dropped transient event after send failure (kind={item.kind}, local_id={item.local_id})"
                )
                continue

            if self._is_terminal_send_error(error_text) or ack.get("drop", False):
                with self._send_cond:
                    if self._send_queue and self._send_queue[0] is item:
                        self._send_queue.popleft()
                item.result = ack
                item.done_event.set()
                self.update_bubble_signal(item.local_id, "failed")
                continue
            retry_delay = get_send_retry_delay_seconds(item.retry_attempt)
            if not can_retry_durable_message(
                item.retry_attempt,
                item.enqueued_monotonic,
                retry_delay,
            ):
                self._fail_delivery_uncertain(item, error_text or "delivery acknowledgement was not received")
                continue
            item.retry_attempt += 1
            self.update_bubble_signal(item.local_id, "waiting")
            time.sleep(retry_delay)

    def _fail_delivery_uncertain(self, item: OutgoingMessage, reason: str) -> None:
        result = delivery_uncertain_result(item.client_msg_id, reason)
        with self._send_cond:
            if self._send_queue and self._send_queue[0] is item:
                self._send_queue.popleft()
        item.result = result
        item.done_event.set()
        self.update_bubble_signal(item.local_id, "failed")
        self.logger.error(
            "Durable message delivery is uncertain "
            f"(local_id={item.local_id}, client_msg_id={item.client_msg_id}, "
            f"retry_attempt={item.retry_attempt}): {reason}"
        )

    def feed_agent_msg(self, payload: AgentMessage): # 接收WS传来的消息，放入队列等待处理
        if getattr(payload, "audio", "") and self.multimedia_stream:
            # 在监听线程排队之前就停止消息回放，服务端在线音频始终拥有优先权。
            self.multimedia_stream.reserve_server_audio()
            if self.server_audio_started:self.server_audio_started()
        self._event_queue.put(payload)
    
    def change_agent_state(self, state: str):
        if self.agent_thinking_signal:
            self.agent_thinking_signal(state)

    def feed_system_message(self, text: str):
        if text and self.system_message_signal:
            self.system_message_signal(text)

    async def process_llm_request(self, payload: dict, on_delta=None) -> dict | None:
        request_id = payload.get("request_id")
        if not request_id:
            return None

        model_type = str(payload.get("type") or "").strip()
        if not model_type:
            return {"request_id": request_id, "error": "missing model type"}
        config = llm_key_storage.get_module_config(model_type) or {}
        api_key = config.get("api_key") or ""
        # 对齐 APP 端：未启用的模块也拒绝请求，避免连接级 client_mode.types 与本地配置不同步时桌面端仍携旧 Key 执行
        if not config.get("enabled") or not api_key:
            return {"request_id": request_id, "error": "no api key configured on client"}
        base_url = config.get("base_url") or ""
        if not base_url:
            return {"request_id": request_id, "error": "LLM 配置不完整，请在 LLM 模型设置中重新保存"}
        model = config.get("model") or ""
        if not model:
            return {"request_id": request_id, "error": "missing provider info"}

        capabilities = config.get("model_capabilities") or {}
        required_kind = str(payload.get("model_kind") or "llm").strip().lower()
        configured_kind = str(config.get("model_kind") or "").strip().lower()
        if required_kind not in {"llm", "vlm"}:
            return {"request_id": request_id, "error": f"服务端下发了未知模型类型：{required_kind}"}
        if configured_kind != required_kind:
            return {
                "request_id": request_id,
                "error": f"本地配置是 {configured_kind or '未知'} 模型，当前调用要求 {required_kind.upper()} 模型",
            }
        use_json = bool(payload.get("use_json"))
        enable_thinking = bool(payload.get("enable_thinking"))
        if use_json and not bool(capabilities.get("can_use_json")):
            return {"request_id": request_id, "error": "当前客户端模型未声明 JSON 输出能力"}
        if enable_thinking and not bool(capabilities.get("can_enable_thinking")):
            return {"request_id": request_id, "error": "当前客户端模型未声明 thinking 能力"}
        if ("prompt" in payload) == ("messages" in payload):
            return {"request_id": request_id, "error": "请提供唯一的 prompt 或 messages"}
        prompt = payload.get("prompt") if "prompt" in payload else payload["messages"]
        if "messages" in payload and (required_kind != "llm" or not isinstance(prompt, list)):
            return {"request_id": request_id, "error": "多消息请求仅支持文本消息列表"}
        if "prompt" in payload and not isinstance(prompt, str):
            return {"request_id": request_id, "error": "prompt 必须为字符串"}
        try:
            body = build_chat_completions_payload(
                prompt=prompt,
                model=model,
                params={**(payload.get("params") or {}), **(config.get("params") or {})},
                enable_thinking=enable_thinking,
                use_json=use_json,
                image_base64=payload.get("image_base64"),
            )
        except ValueError as exc:
            return {"request_id": request_id, "error": str(exc)}
        streaming = {}
        if payload.get("stream") is True:
            if on_delta is None:
                raise ValueError("流式委托缺少增量接收器")
            body.update(stream=True, stream_options={"include_usage": True})
            streaming["on_delta"] = on_delta
        try:
            result = await call_llm_api_async(
                url=f"{base_url.rstrip('/')}/chat/completions",
                api_key=api_key,
                payload=body,
                **streaming,
            )
            if use_json:
                try:
                    json.loads(result["content"])
                except (TypeError, ValueError, json.JSONDecodeError):
                    return {"request_id": request_id, "error": "客户端模型未返回有效 JSON"}
            return {"request_id": request_id, "content": result["content"], "usage": result["usage"]}
        except Exception as exc:
            return {"request_id": request_id, "error": str(exc)}

    def get_llm_mode(self) -> dict[str, object]:
        modules = llm_key_storage.get_llm_modules_config()
        return {
            "stream": True,
            "messages": True,
            "types": [
                str(type_id)
                for type_id, entry in modules.items()
                if isinstance(entry, dict) and entry.get("enabled")
            ]
        }

    def set_signals(
        self,
        response_signal: Callable[[str, str], None],
        update_bubble_signal: Callable[[str, str], None],
        agent_thinking_signal: Callable[[str], None],
        local_tts_state_signal: Callable[[str, str], None] | None = None,
        expression_signal: Callable[[str], None] | None = None,
        system_message_signal: Callable[[str], None] | None = None,
    ):
        self.response_signal = response_signal
        self.update_bubble_signal = update_bubble_signal
        self.agent_thinking_signal = agent_thinking_signal
        self.local_tts_state_signal = local_tts_state_signal
        self.expression_signal = expression_signal
        self.system_message_signal = system_message_signal

    def _on_local_tts_state(self, event: str, conv_uuid: str):
        if self.local_tts_state_signal:
            self.local_tts_state_signal(event, conv_uuid)

    def set_model(self, model: Live2dModel):
        self.model = model
        self.multimedia_stream.model = model

    def _listen_ws_events(self): # 处理线程
        while self._running:
            try:
                payload = self._event_queue.get()
                if payload is None:
                    self._playback_queue.put(None)
                    break
                self._playback_queue.put(self._prepare_agent_message(payload))
            except Exception as exc:
                # 单条消息处理失败不能杀死常驻线程，否则之后所有消息都会静默丢失
                self.logger.error(
                    f"消息预处理线程异常，已跳过该条消息: {type(exc).__name__}: {exc}"
                )
                continue

    def _process_playback_events(self):
        while self._running:
            try:
                prepared = self._playback_queue.get()
                if prepared is None:
                    break
                self.process_transport_message(prepared.response, audio_saved=prepared.audio_saved)
            except Exception as exc:
                # 展示/播放失败同样只跳过当前消息，保持线程存活以便后续消息继续处理
                self.logger.error(
                    f"消息展示/播放线程异常，已跳过该条消息: {type(exc).__name__}: {exc}"
                )
                continue

    def _next_local_id(self, prefix: str) -> str:
        self._reply_counter += 1
        return f"{prefix}_{int(time.time() * 1000)}_{self._reply_counter}"

    def _next_client_msg_id(self) -> str:
        return f"c-{uuid.uuid4().hex[:12]}"


    def _send_one(self, item: OutgoingMessage) -> dict:
        if item.kind == "text":
            return self.send_text_func(item.payload["text"], ack_timeout=1.0, client_msg_id=item.client_msg_id)
        if item.kind == "proactive":
            return self.send_text_func(
                item.payload["text"],
                is_proactive=True,
                ack_timeout=1.0,
                client_msg_id=item.client_msg_id,
            )
        if item.kind == "image":
            return self.send_image_func(
                image_base64=item.payload["image_base64"],
                mime_type=item.payload["mime_type"],
                image_client_path=item.payload["image_client_path"],
                ack_timeout=5.0,
                client_msg_id=item.client_msg_id,
            )
        if item.kind == "typing":
            return self.send_typing_func(
                text_length=item.payload["text_length"],
                ack_timeout=1.0,
                client_msg_id=item.client_msg_id,
            )
        if item.kind == "touch":
            payload = item.payload
            touch_area = payload.get("touchArea") or payload.get("touch_area", "")
            kwargs = {"touch_area": touch_area, "ack_timeout": 1.0, "client_msg_id": item.client_msg_id}
            if "click_frequency" in payload:
                kwargs["click_frequency"] = payload["click_frequency"]
            if "timeSinceLastSentTouch" in payload:
                kwargs["touch_meta"] = {
                    "timeSinceLastSentTouch": payload["timeSinceLastSentTouch"],
                    "touchCount": payload.get("touchCount", 1),
                }
            return self.send_touch_func(**kwargs)
        return {"ok": False, "request_id": None, "error": f"Unknown outgoing kind: {item.kind}", "drop": True}

    def _prepare_image_payload(self, image_path: str) -> dict:
        return prepare_image_payload(image_path)
    
    def _save_audio_to_temp(self, audio_data: bytes, uuid: str | None, postfix: str) -> str:
        if uuid and hasattr(self.network_client, "save_cached_tts"):
            return self.network_client.save_cached_tts(uuid, audio_data)
        try:
            cwd = os.getcwd()
            if uuid and not self._is_safe_uuid(uuid):
                self.logger.error(f"Unsafe uuid for audio file: {uuid}")
                return ""
            safe_uuid = uuid or datetime.datetime.now().strftime("%Y%m%d%H%M%S")
            new_file_path = os.path.join(
                cwd,
                "temp",
                "tts_output",
                safe_uuid + postfix,
            )
            os.makedirs(os.path.dirname(new_file_path), exist_ok=True)
            with open(new_file_path, "wb") as f:
                f.write(audio_data)
            return new_file_path
        except Exception as exc:
            self.logger.error(f"Failed to save audio to temp: {exc}")
            return ""

    @staticmethod
    def _is_terminal_send_error(error_text: str) -> bool:
        text = error_text.lower()
        if "failed to read image file" in text:
            return True
        return False

    @staticmethod
    def _is_safe_uuid(value: str | None) -> bool:
        if not value:
            return False
        return re.fullmatch(r"[A-Za-z0-9_-]+", value) is not None
