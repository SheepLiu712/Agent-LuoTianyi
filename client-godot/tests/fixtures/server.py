"""Loopback contract fixture; never imports or starts the production server.

Defaults: username=tester, password=fixture-password, character_id=luotianyi.
GET /__fixture__/state exposes deterministic settings/counters. POST /__fixture__/config
updates settings (see FixtureState.config). POST /__fixture__/reset restores defaults.
key_id identifies the PEM returned by /auth/public_key; clients need not send key_id.
Set rotate_once=true to reject the first encrypted request and publish fixture-key-2.
Set accept_key_id=fixture-key-2 to accept only ciphertext for that certificate key.
SSE scenarios: normal/error/json_error/truncated/invalid_json/slow/runtime_not_ready.
WS scenarios: normal/playback/legacy_playback/nack/processing_failed/changed/close_1013/close_1008/runtime_not_ready.
All files, including certificates, are generated under --state-dir (OS temp only).
"""

from __future__ import annotations

import argparse
import base64
import copy
import json
import select
import signal
import socket
import ssl
import struct
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from urllib.parse import parse_qs, unquote, urlsplit

sys.dont_write_bytecode = True

from protocol import MAX_PACKET, decrypt_password, frame, read_exact, read_frame, websocket_accept
from tls_certs import account_material, generate_certificates, temporary_path

Json = dict[str, Any]
FIXED_TS = 1700000000
PCM_BYTES = b"\x00\x00\x01\x00" * 1000
MEDIA_BYTES = b"RIFF" + struct.pack("<I", 36 + len(PCM_BYTES)) + b"WAVEfmt "
MEDIA_BYTES += struct.pack("<IHHIIHH", 16, 1, 1, 16000, 32000, 2, 16)
MEDIA_BYTES += b"data" + struct.pack("<I", len(PCM_BYTES)) + PCM_BYTES
IMAGE_BYTES = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
)


def encode_json(value: Any) -> bytes:
    return json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode("utf-8")


def error_body(code: str, message: str) -> Json:
    return {"detail": {"code": code, "message": message}}


class FixtureState:
    def __init__(self, paths: dict[str, Path]) -> None:
        self.lock = threading.RLock()
        self.keys = {
            "fixture-key-1": account_material(paths["key"]),
            "fixture-key-2": account_material(paths["untrusted_key"]),
        }
        self.reset()

    def reset(self) -> None:
        with self.lock:
            self.config: Json = {
                "username": "tester", "password": "fixture-password", "user_id": "fixture-user",
                "login_token": "fixture-login-token", "message_token": "fixture-message-token",
                "character_id": "luotianyi", "history_epoch": "fixture-epoch-1",
                "public_key_id": "fixture-key-1", "accept_key_id": "fixture-key-1", "rotate_once": False,
                "ws_scenario": "normal", "ws_fragment_bytes": 0, "sse_scenario": "normal",
                "sse_delay_ms": 15, "http_status": 0,
            }
            self.counters: Json = {"public_keys": 0, "auth_requests": 0, "sse_cancelled": 0, "sse_completed": 0}
            self.rows = [self.row(index, "user" if index % 2 else "assistant", f"fixture message {index}")
                         for index in range(1, 4)]
            self.receipts: dict[str, Json] = {}

    def row(self, index: int, source: str, content: str, request_id: str = "") -> Json:
        return {"uuid": f"00000000-0000-4000-8000-{index:012d}", "index": index,
                "source": source, "type": "text", "content": content, "timestamp": FIXED_TS + index,
                "client_request_id": request_id or None, "media": []}

    def snapshot(self) -> Json:
        with self.lock:
            return copy.deepcopy({"config": self.config, "counters": self.counters, "latest_index": len(self.rows)})

    def configure(self, values: Json) -> None:
        with self.lock:
            if set(values) - self.config.keys():
                raise ValueError("unknown fixture setting")
            for key, value in values.items():
                expected = type(self.config[key])
                if type(value) is not expected:
                    raise ValueError(f"{key} must have type {expected.__name__}")
                if key in ("accept_key_id", "public_key_id") and value not in self.keys:
                    raise ValueError("unknown key_id")
                if key in ("ws_fragment_bytes", "sse_delay_ms", "http_status") and value < 0:
                    raise ValueError("negative fixture size/delay/status")
                if key == "http_status" and value != 0 and not 400 <= value <= 599:
                    raise ValueError("http_status must be 0 or an HTTP error status")
            self.config.update(values)

    def public_key(self) -> Json:
        with self.lock:
            self.counters["public_keys"] += 1
            key_id = self.config["public_key_id"]
            return {"public_key": self.keys[key_id][0], "key_id": key_id}

    def authenticate(self, operation: str, payload: Json) -> tuple[int, Json]:
        with self.lock:
            self.counters["auth_requests"] += 1
            if operation == "auto_login":
                valid = payload.get("username") == self.config["username"]
                valid = valid and payload.get("token") == self.config["login_token"]
            else:
                if self.config["rotate_once"]:
                    self.config.update(rotate_once=False, public_key_id="fixture-key-2", accept_key_id="fixture-key-2")
                    return 400, error_body("PASSWORD_DECRYPT_FAILED", "fixture key rotated")
                key = self.keys[self.config["accept_key_id"]]
                try:
                    field = "new_password" if operation == "reset_account" else "password"
                    password = decrypt_password(payload.get(field, ""), key[1], key[3])
                except (ValueError, TypeError, UnicodeError):
                    return 400, error_body("PASSWORD_DECRYPT_FAILED", "password decryption failed")
                valid = password == self.config["password"]
                if operation == "login":
                    valid = valid and payload.get("username") == self.config["username"]
                elif operation in ("register", "reset_account"):
                    valid = valid and payload.get("invite_code") == "fixture-invite"
                else:
                    return 404, error_body("NOT_FOUND", "unknown account operation")
            if not valid:
                return 401, error_body("AUTH_REJECTED", "账号或密码错误")
            if operation == "register":
                return 200, {"message": "registered", "user_id": self.config["user_id"]}
            if operation == "reset_account":
                return 200, {"message": "reset", "username": payload.get("new_username", "tester")}
            # 与服务端登录契约一致，稳定账号标识只来自历史状态。
            return 200, {"user_id": self.config["username"], "login_token": self.config["login_token"],
                         "message_token": self.config["message_token"]}

    def history(self, path: str, query: dict[str, list[str]]) -> tuple[int, Json]:
        with self.lock:
            character = query.get("character_id", [self.config["character_id"]])[0]
            epoch = self.config["history_epoch"]
            if path == "/history/state":
                return 200, {"user_id": self.config["user_id"], "character_id": character,
                             "history_epoch": epoch, "latest_index": len(self.rows)}
            if query.get("history_epoch", [""])[0] != epoch:
                return 409, error_body("HISTORY_EPOCH_MISMATCH", "history epoch changed")
            after = int(query.get("after_index", ["0"])[0])
            through = int(query.get("through_index", [str(len(self.rows))])[0])
            limit = int(query.get("limit", ["30"])[0])
            direction = query.get("direction", ["desc"])[0]
            if query.get("protocol_version", [""])[0] != "2" or not 1 <= limit <= 200:
                raise ValueError("history requires protocol_version=2 and limit=1..200")
            if not 0 <= after <= through <= len(self.rows) or direction not in ("asc", "desc"):
                raise ValueError("invalid history range/direction")
            candidates = [row for row in self.rows if after < row["index"] <= through]
            chosen = candidates[-limit:] if direction == "desc" else candidates[:limit]
            more = len(candidates) > limit
            lo = chosen[0]["index"] - 1 if more and direction == "desc" else after
            hi = chosen[-1]["index"] if more and direction == "asc" else through
            boundary = lo if direction == "desc" else hi
            return 200, {"history_epoch": epoch, "items": copy.deepcopy(chosen),
                         "covered_range": {"after_index": lo, "through_index": hi},
                         "snapshot_latest_index": len(self.rows), "has_more": more,
                         "next_boundary": boundary if more else None}

    def medium(self, uuid: str, purpose: str) -> tuple[bytes, str]:
        exists = uuid in {row["uuid"] for row in self.rows} or uuid == "fixture-media"
        if not exists or purpose not in ("image", "user_audio", "assistant_tts"):
            return b"", "application/octet-stream"
        return (IMAGE_BYTES, "image/png") if purpose == "image" else (MEDIA_BYTES, "audio/wav")

    def websocket_events(self, packet: Json) -> list[Json]:
        with self.lock:
            kind, payload = packet.get("type", ""), packet.get("payload", {})
            if not isinstance(payload, dict):
                raise ValueError("packet payload must be an object")
            if kind == "user_auth":
                if (payload.get("username") != self.config["username"]
                        or payload.get("token") != self.config["message_token"]):
                    return [{"type": "auth_error", "payload": {"code": "AUTH_REJECTED"}}]
                scenario = self.config["ws_scenario"]
                auth = {}
                if scenario == "playback" and "chat_playback_v1" in payload.get("capabilities", []):
                    auth["capabilities"] = ["chat_playback_v1"]
                events = [{"type": "auth_ok", "payload": auth}, {"type": "chat.ready", "payload": {
                    "schema_version": 1, "character_id": self.config["character_id"],
                    "interaction_id": "fixture-interaction", "history_epoch": self.config["history_epoch"],
                }}]
                if scenario in ("playback", "legacy_playback"):
                    events.extend([
                        {"type": "agent_message", "payload": {
                            "uuid": "spoken", "text": "hello", "is_final_package": False,
                            "audio": base64.b64encode(MEDIA_BYTES).decode("ascii")}},
                        {"type": "agent_message", "payload": {
                            "uuid": "spoken", "is_final_package": True, "playback_required": True}},
                    ])
                return events
            if kind.startswith("playback."):
                return [{"type": "fixture.received", "payload": packet}]
            if kind == "hb_ping":
                return [{"type": "hb_pong", "payload": {"ping_id": payload.get("ping_id")}}]
            message_id = packet.get("client_msg_id", "")
            if not isinstance(message_id, str) or not message_id:
                return []
            scenario = self.config["ws_scenario"]
            if scenario == "nack":
                rejection = {"ok": False, "code": "FIXTURE_REJECTED", "retryable": False,
                             "client_msg_id": message_id}
                return [{"type": "server_ack", "reply_to": message_id, "payload": rejection},
                        {"type": "server_nack", "reply_to": message_id, "payload": rejection}]
            duplicate = message_id in self.receipts
            if duplicate:
                item = self.receipts[message_id]
            else:
                request_id = str(payload.get("client_request_id", message_id))
                item = self.row(len(self.rows) + 1, "user", str(payload.get("message", "fixture message")), request_id)
                self.rows.append(item)
                self.receipts[message_id] = item
            receipt = {"ok": True, "client_msg_id": message_id, "message_uuid": item["uuid"],
                       "index": item["index"], "history_epoch": self.config["history_epoch"],
                       "client_request_id": item["client_request_id"], "duplicate": duplicate}
            result = [{"type": "server_ack", "reply_to": message_id, "payload": receipt}]
            if scenario == "processing_failed":
                result.append({"type": "message.processing_failed", "payload": {
                    "message_uuid": item["uuid"], "client_request_id": item["client_request_id"],
                    "code": "FIXTURE_PROCESSING_FAILED"}})
            else:
                result.append({"type": "message.committed", "payload": {
                    "history_epoch": self.config["history_epoch"], "item": copy.deepcopy(item)}})
                if scenario == "changed":
                    self.config["history_epoch"] = "fixture-epoch-2"
                    result.append({"type": "history.changed", "payload": {
                        "history_epoch": self.config["history_epoch"], "latest_index": len(self.rows)}})
            return result


def sse_chunks(scenario: str = "normal") -> list[bytes]:
    first = b"data: " + encode_json({"choices": [{"delta": {"content": "你好"}, "finish_reason": None}]}) + b"\n\n"
    split = first.index("你".encode("utf-8")) + 1
    chunks = [first[:split], first[split:split + 1], first[split + 1:]]
    if scenario == "error":
        return chunks + [b"event: error\ndata: {\"message\":\"fixture error\"}\n\n"]
    if scenario == "json_error":
        return chunks + [b"data: {\"error\":{\"message\":\"fixture error\"}}\n\n"]
    if scenario == "invalid_json":
        return chunks + [b"data: {broken}\n\n"]
    if scenario == "truncated":
        return chunks + [b"data: {\"delta\":"]
    chunks.append(b"data: " + encode_json({"choices": [{"delta": {"content": "，世界🌍"}, "finish_reason": "stop"}]})
                  + b"\r\n\r\n")
    chunks.append(b"data: " + encode_json({"choices": [], "usage": {
        "prompt_tokens": 3, "completion_tokens": 4, "total_tokens": 7}}) + b"\n\n")
    return chunks + [b"data: [DONE]\n\n"]


class FixtureServer(ThreadingHTTPServer):
    daemon_threads = False
    block_on_close = True
    allow_reuse_address = True

    def __init__(self, port: int, state: FixtureState, stop: threading.Event, verbose: bool) -> None:
        self.state, self.stop, self.verbose = state, stop, verbose
        self.active: set[socket.socket] = set()
        self.active_lock = threading.Lock()
        self.context: ssl.SSLContext | None = None
        super().__init__(("127.0.0.1", port), Handler)

    def process_request_thread(self, request: socket.socket, address: tuple[str, int]) -> None:
        request.settimeout(5)
        with self.active_lock:
            self.active.add(request)
        try:
            if self.context is not None:
                wrapped = self.context.wrap_socket(request, server_side=True, do_handshake_on_connect=False)
                with self.active_lock:
                    self.active.discard(request)
                    self.active.add(wrapped)
                request = wrapped
                request.do_handshake()
            self.finish_request(request, address)
        except (OSError, EOFError):
            pass
        finally:
            self.shutdown_request(request)
            with self.active_lock:
                self.active.discard(request)

    def close_connections(self) -> None:
        with self.active_lock:
            for connection in tuple(self.active):
                try:
                    connection.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass
                connection.close()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    rbufsize = 0
    server: FixtureServer

    def log_message(self, fmt: str, *args: Any) -> None:
        if self.server.verbose:
            print(fmt % args, file=sys.stderr, flush=True)

    def date_time_string(self, timestamp: float | None = None) -> str:
        return "Tue, 14 Nov 2023 22:13:20 GMT"

    def do_GET(self) -> None:
        self._dispatch()

    def do_POST(self) -> None:
        self._dispatch()

    def _body(self) -> Json:
        if "chunked" in self.headers.get("Transfer-Encoding", "").lower():
            output = bytearray()
            while True:
                line = self.rfile.readline(128)
                length = int(line.split(b";", 1)[0].strip(), 16)
                if length < 0 or length > MAX_PACKET - len(output):
                    raise ValueError("request body too large")
                if length == 0:
                    while True:
                        trailer = self.rfile.readline(8193)
                        if not trailer or trailer == b"\r\n":
                            break
                        if len(trailer) > 8192:
                            raise ValueError("trailer too large")
                    break
                output.extend(read_exact(self.rfile, length))
                if read_exact(self.rfile, 2) != b"\r\n":
                    raise ValueError("invalid chunk terminator")
            raw = bytes(output)
        else:
            length = int(self.headers.get("Content-Length", "0"))
            if not 0 <= length <= MAX_PACKET:
                raise ValueError("request body too large")
            raw = read_exact(self.rfile, length)
            if len(raw) != length:
                raise ValueError("truncated request body")
        value = json.loads(raw) if raw else {}
        if not isinstance(value, dict):
            raise ValueError("request body must be a JSON object")
        return value

    def _dispatch(self) -> None:
        try:
            parsed = urlsplit(self.path)
            path, query = parsed.path, parse_qs(parsed.query)
            if path == "/user/data/export" and self.command == "GET":
                self._json(409, {"detail": {
                    "code": "USER_DATA_TRANSFER_RESTORE_PENDING", "preview_id": "preview-v2",
                    "scope": "memory", "committed": True, "failed_phase": "index", "backup_id": "saved",
                }})
                return
            if path == "/user/data/import/preview" and self.command == "POST":
                # 只校验上传协议，归档解析由服务端集成测试覆盖。
                sample = b"PK\x03\x04fixture"
                if (query != {"scope": ["memory"]} or self.headers.get("Content-Type") != "application/octet-stream"
                        or int(self.headers.get("Content-Length", 0)) != len(sample)
                        or self.rfile.read(len(sample)) != sample):
                    self._json(400, error_body("INVALID_UPLOAD", "归档预览请求无效"))
                else:
                    self._json(200, {"preview_id": "preview-v2", "scope": "memory", "source_format": "native"})
                return
            payload = self._body() if self.command == "POST" else {}
            if path == "/user/data/import/commit" and self.command == "POST":
                mode = payload.get("mode")
                if mode not in ("merge", "replace") or payload != {
                    "preview_id": "preview-v2", "mode": mode, "confirm_replace": mode == "replace"
                }:
                    self._json(422, error_body("INVALID_COMMIT", "归档提交请求无效"))
                else:
                    self._json(200, {"success": True, "committed": True})
                return
            if path == "/chat_ws" and self.headers.get("Upgrade", "").lower() == "websocket":
                self._websocket()
                return
            if path == "/__fixture__/state":
                self._json(200, self.server.state.snapshot())
                return
            if path in ("/__fixture__/config", "/__fixture__/reset") and self.command == "POST":
                if path.endswith("reset"):
                    self.server.state.reset()
                else:
                    self.server.state.configure(payload)
                self._json(200, self.server.state.snapshot())
                return
            settings = self.server.state.snapshot()["config"]
            if settings["http_status"]:
                status = settings["http_status"]
                self._json(status, error_body("SYSTEM_RUNTIME_NOT_READY" if status == 503 else "HTTP_ERROR",
                                              "fixture runtime unavailable"))
                return
            if path == "/auth/public_key" and self.command == "GET":
                self._json(200, self.server.state.public_key())
            elif path.startswith("/auth/") and self.command == "POST":
                self._json(*self.server.state.authenticate(path.removeprefix("/auth/"), payload))
            elif path in ("/history", "/history/state") and self.command == "GET":
                if self._authorized(settings):
                    self._json(*self.server.state.history(path, query))
            elif path.startswith("/media/"):
                if self._authorized(settings):
                    self._media(path, query, payload, settings)
            elif path in ("/chat/completions", "/v1/chat/completions") and self.command == "POST":
                self._sse(settings)
            else:
                self._json(404, error_body("NOT_FOUND", "fixture route not found"))
        except (ValueError, TypeError, KeyError) as error:
            self.close_connection = True
            self._json(400, error_body("INVALID_INPUT", str(error)))
        except (OSError, EOFError):
            self.close_connection = True

    def _authorized(self, settings: Json) -> bool:
        if self.headers.get("Authorization") == "Bearer " + settings["message_token"]:
            return True
        self._json(401, error_body("AUTH_REJECTED", "invalid fixture message token"))
        return False

    def _json(self, status: int, value: Json) -> None:
        self._bytes(status, encode_json(value), "application/json; charset=utf-8")

    def _bytes(self, status: int, data: bytes, content_type: str) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
        self.wfile.flush()

    def _media(self, path: str, query: dict[str, list[str]], payload: Json, settings: Json) -> None:
        epoch = payload.get("history_epoch", "") if path == "/media/status" else query.get("history_epoch", [""])[0]
        if epoch != settings["history_epoch"]:
            self._json(409, error_body("HISTORY_EPOCH_MISMATCH", "history epoch changed"))
            return
        with self.server.state.lock:
            if path == "/media/status" and self.command == "POST":
                items: list[Json] = []
                for item in payload.get("items", []):
                    uuid, purpose = item.get("message_uuid", ""), item.get("purpose", "")
                    data, mime = self.server.state.medium(uuid, purpose)
                    duration = 125 if data and purpose != "image" else 0
                    items.append({"message_uuid": uuid, "purpose": purpose, "available": bool(data),
                                  "mime_type": mime, "byte_length": len(data), "duration_ms": duration})
                self._json(200, {"history_epoch": epoch, "items": items})
                return
            pieces = path.split("/")
            if len(pieces) == 5 and pieces[2] == "messages" and self.command == "GET":
                data, mime = self.server.state.medium(unquote(pieces[3]), unquote(pieces[4]))
                if data:
                    self._bytes(200, data, mime)
                    return
        self._json(404, error_body("NOT_FOUND", "fixture media missing"))

    def _sse(self, settings: Json) -> None:
        scenario = settings["sse_scenario"]
        if scenario == "runtime_not_ready":
            self._json(503, error_body("SYSTEM_RUNTIME_NOT_READY", "fixture runtime unavailable"))
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Transfer-Encoding", "chunked")
        self.send_header("Cache-Control", "no-cache")
        self.end_headers()
        delay = settings["sse_delay_ms"] / 1000
        if scenario == "slow":
            delay = max(delay, 0.25)
        try:
            for piece in sse_chunks(scenario):
                self.wfile.write(f"{len(piece):X}\r\n".encode("ascii") + piece + b"\r\n")
                self.wfile.flush()
                if self.server.stop.wait(delay):
                    return
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
            with self.server.state.lock:
                self.server.state.counters["sse_completed"] += 1
        except OSError:
            with self.server.state.lock:
                self.server.state.counters["sse_cancelled"] += 1
            self.close_connection = True

    def _websocket(self) -> None:
        if self.command != "GET" or self.headers.get("Sec-WebSocket-Version") != "13":
            raise ValueError("WebSocket requires GET and version 13")
        accept = websocket_accept(self.headers.get("Sec-WebSocket-Key", ""))
        self.send_response(101)
        self.send_header("Upgrade", "websocket")
        self.send_header("Connection", "Upgrade")
        self.send_header("Sec-WebSocket-Accept", accept)
        protocols = self.headers.get("Sec-WebSocket-Protocol", "").split(",")
        if protocols[0].strip():
            self.send_header("Sec-WebSocket-Protocol", protocols[0].strip())
        self.end_headers()
        self.wfile.flush()
        self.close_connection = True
        self.connection.settimeout(0.5)
        self._ws_loop()

    def _ws_send(self, event: Json) -> None:
        encoded = encode_json(event)
        fragment_size = self.server.state.snapshot()["config"]["ws_fragment_bytes"]
        if fragment_size:
            for offset in range(0, len(encoded), fragment_size):
                part = encoded[offset:offset + fragment_size]
                self.wfile.write(frame(part, 1 if offset == 0 else 0, offset + fragment_size >= len(encoded)))
        else:
            self.wfile.write(frame(encoded))
        self.wfile.flush()

    def _ws_loop(self) -> None:
        pending = bytearray()
        fragmented = False
        authenticated = False
        try:
            while not self.server.stop.is_set():
                readable, _, _ = select.select([self.connection], [], [], 0.2)
                if not readable and not (isinstance(self.connection, ssl.SSLSocket) and self.connection.pending()):
                    continue
                final, opcode, data = read_frame(self.rfile)
                if opcode == 8:
                    if len(data) == 1:
                        raise ValueError("invalid close frame")
                    if data:
                        code = struct.unpack("!H", data[:2])[0]
                        valid = code in (1000, 1001, 1002, 1003, 1007, 1008, 1009, 1010, 1011, 1012, 1013, 1014)
                        if not valid and not 3000 <= code <= 4999:
                            raise ValueError("invalid close code")
                        data[2:].decode("utf-8", errors="strict")
                    self.wfile.write(frame(data, 8))
                    self.wfile.flush()
                    return
                if opcode in (9, 10):
                    if opcode == 9:
                        self.wfile.write(frame(data, 10))
                        self.wfile.flush()
                    continue
                if opcode == 2 or (opcode == 0 and not fragmented) or (opcode == 1 and fragmented):
                    raise ValueError("invalid message fragmentation/type")
                pending.extend(data)
                if len(pending) > MAX_PACKET:
                    raise ValueError("message too large")
                fragmented = not final
                if not final:
                    continue
                packet = json.loads(pending.decode("utf-8"))
                pending.clear()
                if not isinstance(packet, dict) or not isinstance(packet.get("type"), str):
                    raise ValueError("invalid packet")
                settings = self.server.state.snapshot()["config"]
                if packet["type"] == "user_auth":
                    scenario = settings["ws_scenario"]
                    if scenario in ("close_1013", "close_1008", "runtime_not_ready"):
                        code = 1008 if scenario == "close_1008" else 1013
                        reason = b"fixture close" if code == 1008 else b""
                        self.wfile.write(frame(struct.pack("!H", code) + reason, 8))
                        self.wfile.flush()
                        time.sleep(0.3)
                        return
                elif not authenticated:
                    self.wfile.write(frame(struct.pack("!H", 1008) + b"authenticate first", 8))
                    self.wfile.flush()
                    time.sleep(0.3)
                    return
                events = self.server.state.websocket_events(packet)
                for event in events:
                    self._ws_send(event)
                if packet["type"] == "user_auth":
                    authenticated = bool(events and events[0]["type"] == "auth_ok")
                    if not authenticated:
                        self.wfile.write(frame(struct.pack("!H", 1008), 8))
                        self.wfile.flush()
                        time.sleep(0.3)
                        return
        except (ValueError, UnicodeError):
            self.wfile.write(frame(struct.pack("!H", 1002) + b"protocol error", 8))
            self.wfile.flush()
        except (OSError, EOFError):
            pass


class FixtureRuntime:
    def __init__(self, directory: Path, port: int = 0, tls_port: int = 0,
                 untrusted_tls_port: int = 0, verbose: bool = False) -> None:
        self.paths = generate_certificates(directory)
        self.state = FixtureState(self.paths)
        self.stop = threading.Event()
        self.servers: list[FixtureServer] = []
        self.threads: list[threading.Thread] = []
        try:
            for target_port, prefix in ((port, None), (tls_port, ""), (untrusted_tls_port, "untrusted_")):
                server = FixtureServer(target_port, self.state, self.stop, verbose)
                self.servers.append(server)
                if prefix is not None:
                    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
                    context.minimum_version = ssl.TLSVersion.TLSv1_2
                    context.load_cert_chain(self.paths[prefix + "cert"], self.paths[prefix + "key"])
                    server.context = context
                thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05})
                thread.start()
                self.threads.append(thread)
        except Exception:
            self.close()
            raise

    def ready_line(self) -> str:
        http, tls, untrusted = (server.server_port for server in self.servers)
        return f"READY http={http} ws={http} tls={tls} untrusted_tls={untrusted}"

    def close(self) -> None:
        self.stop.set()
        for server in self.servers[:len(self.threads)]:
            server.shutdown()
        for server in self.servers:
            server.close_connections()
            server.server_close()
        for thread in self.threads:
            thread.join(timeout=5)
            if thread.is_alive():
                raise RuntimeError("fixture listener did not stop")


def watch_stdin(stop: threading.Event) -> None:
    try:
        while sys.stdin.buffer.read(1):
            pass
    except (OSError, ValueError):
        pass
    stop.set()


def main() -> int:
    sys.stdout.reconfigure(encoding="utf-8")
    sys.stderr.reconfigure(encoding="utf-8")
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--tls-port", type=int, default=0)
    parser.add_argument("--untrusted-tls-port", type=int, default=0)
    parser.add_argument("--state-dir")
    parser.add_argument("--verbose", action="store_true")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        from self_test import run_self_tests
        return run_self_tests()
    with tempfile.TemporaryDirectory(prefix="godot-contract-") as scratch:
        directory = temporary_path(args.state_dir) if args.state_dir else Path(scratch)
        runtime = FixtureRuntime(directory, args.port, args.tls_port, args.untrusted_tls_port, args.verbose)
        for signum in (signal.SIGINT, signal.SIGTERM):
            signal.signal(signum, lambda _signum, _stack: runtime.stop.set())
        threading.Thread(target=watch_stdin, args=(runtime.stop,), daemon=True).start()
        try:
            print("CA=" + str(runtime.paths["ca"]), flush=True)
            print(runtime.ready_line(), flush=True)
            runtime.stop.wait()
        finally:
            runtime.close()
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as error:
        print(f"FAIL fixture_server: {error}", file=sys.stderr, flush=True)
        raise SystemExit(1)
