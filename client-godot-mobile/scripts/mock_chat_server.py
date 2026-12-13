#!/usr/bin/env python3
"""Synthetic chat.v1 mock server for the Godot mobile client.

TEST ONLY. This server never touches production data, never stores a private
key on disk, and only speaks the loopback addresses explicitly passed to it.

What it serves
--------------

* ``GET /healthz`` - readiness probe.
* ``GET /auth/public_key`` - the in-memory synthetic RSA public key.
* ``POST /auth/login`` - decrypts the base64 OAEP(SHA-256 / MGF1-SHA-256)
  password with the in-memory private key and returns ``user_id`` (the login
  name, mirroring the real contract), ``login_token`` and ``message_token``.
* ``GET /history/state`` - stable synthetic UUID identity and the latest index.
* ``GET /history`` - protocol v2 pages over a 45-message synthetic history so
  the first screen and at least one older page can be exercised.
* ``WS /chat_ws`` - chat.v1 handshake (only ``negative_ack_v1`` is accepted),
  text ACK, synthetic Chinese reply and one offline message after a reconnect.

Every synthetic account and password below is a test fixture. Token and
ciphertext values are never printed; account names and capability markers are,
so tests can assert on them.

Manual Android smoke test
-------------------------

Run the mock on the workstation, then map it into the device::

    python client-godot-mobile/scripts/mock_chat_server.py
    adb reverse tcp:8765 tcp:8765

In the app use ``http://127.0.0.1:8765`` with one of the test accounts printed
at startup, then log in and chat. The public key stays synthetic, TLS is not
weakened, and no production endpoint is contacted.
"""

from __future__ import annotations

import argparse
import asyncio
import base64
import binascii
import hashlib
import json
import secrets
import signal
import sys
import time
import uuid
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any
from urllib.parse import parse_qs, urlsplit

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa

WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
OAEP_PADDING = padding.OAEP(
    mgf=padding.MGF1(algorithm=hashes.SHA256()),
    algorithm=hashes.SHA256(),
    label=None,
)
PROTOCOL_VERSION = 2
CHARACTER_ID = "tianyi-mock"
HISTORY_EPOCH = "mock-epoch-static"
SEED_MESSAGE_COUNT = 45
MAX_TEXT_LENGTH = 2000
MAX_BODY_BYTES = 64 * 1024
MAX_FRAME_BYTES = 1024 * 1024
NEGATIVE_ACK_TRIGGER = "__mock_negative_ack__"
AUTH_CLOSE_CODE = 1008

DEFAULT_ACCOUNTS: tuple[tuple[str, str], ...] = (
    ("test-user", "测试口令·洛天依☆"),
    ("test-android", "洛天依 移动端 ☆ 密码"),
)

REASONS = {
    200: "OK",
    400: "Bad Request",
    401: "Unauthorized",
    404: "Not Found",
    405: "Method Not Allowed",
    409: "Conflict",
    413: "Payload Too Large",
    500: "Internal Server Error",
}

SEED_BASE = datetime(2026, 12, 13, 0, 0, 0, tzinfo=timezone.utc)


def now_ms() -> int:
    return int(time.time() * 1000)


def iso_now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def seed_timestamp(index: int) -> str:
    moment = SEED_BASE + timedelta(seconds=index)
    return moment.strftime("%Y-%m-%dT%H:%M:%SZ")


def envelope(kind: str, payload: dict[str, Any], reply_to: str | None = None) -> dict[str, Any]:
    frame: dict[str, Any] = {"type": kind, "ts": now_ms(), "payload": payload}
    if reply_to:
        frame["reply_to"] = reply_to
    return frame


class Account:
    """One synthetic account with an in-memory, append-only history."""

    def __init__(self, username: str, password: str) -> None:
        self.username = username
        self.password = password
        self.user_id = str(uuid.uuid5(uuid.NAMESPACE_URL, f"agentluo-mock:{username}"))
        self.items: list[dict[str, Any]] = []
        self.ws_connections = 0
        self.offline_injected = False
        self._seed_history()

    def latest_index(self) -> int:
        return len(self.items)

    def append(self, source: str, content: str, client_request_id: str = "") -> dict[str, Any]:
        item = {
            "uuid": str(uuid.uuid4()),
            "index": len(self.items) + 1,
            "type": "text",
            "source": source,
            "content": content,
            "timestamp": iso_now(),
            "client_request_id": client_request_id,
            "media": [],
        }
        self.items.append(item)
        return item

    def _seed_history(self) -> None:
        for index in range(1, SEED_MESSAGE_COUNT + 1):
            if index % 2:
                source = "user"
                content = f"合成历史提问 {index}：今天适合听什么歌？"
            else:
                source = "agent"
                content = f"合成历史回复 {index}：推荐一首合成练习曲，编号 {index}。"
            self.items.append(
                {
                    "uuid": str(uuid.uuid4()),
                    "index": index,
                    "type": "text",
                    "source": source,
                    "content": content,
                    "timestamp": seed_timestamp(index),
                    "client_request_id": "",
                    "media": [],
                }
            )


class MockChatServer:
    def __init__(
        self,
        host: str,
        port: int,
        accounts: list[Account],
        quiet: bool = False,
    ) -> None:
        self.host = host
        self.port = port
        self.accounts = {account.username: account for account in accounts}
        self.tokens: dict[str, str] = {}
        self.quiet = quiet
        self._private_key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        self._public_pem = (
            self._private_key.public_key()
            .public_bytes(
                serialization.Encoding.PEM,
                serialization.PublicFormat.SubjectPublicKeyInfo,
            )
            .decode("ascii")
        )
        self._server: asyncio.AbstractServer | None = None
        self._connections: set[asyncio.Task[Any]] = set()

    @property
    def public_pem(self) -> str:
        return self._public_pem

    async def start(self) -> int:
        self._server = await asyncio.start_server(self._handle_connection, self.host, self.port)
        socket = self._server.sockets[0]
        self.port = int(socket.getsockname()[1])
        return self.port

    async def close(self) -> None:
        if self._server is not None:
            self._server.close()
            await self._server.wait_closed()
        tasks = [task for task in self._connections if not task.done()]
        for task in tasks:
            task.cancel()
        if tasks:
            await asyncio.gather(*tasks, return_exceptions=True)

    def log(self, message: str) -> None:
        if not self.quiet:
            print(f"mock: {message}", flush=True)

    def print_banner(self) -> None:
        self.log(f"chat.v1 TEST-ONLY mock listening on http://{self.host}:{self.port}")
        self.log(f"  websocket: ws://{self.host}:{self.port}/chat_ws")
        self.log("  synthetic RSA-2048 private key lives only in this process memory")
        for account in self.accounts.values():
            self.log(
                f"  TEST ACCOUNT user={account.username} password={account.password} "
                f"history_user_id={account.user_id}"
            )

    async def _handle_connection(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        task = asyncio.current_task()
        if task is not None:
            self._connections.add(task)
        try:
            await self._dispatch(reader, writer)
        except (asyncio.IncompleteReadError, asyncio.LimitOverrunError, ConnectionError):
            pass
        except asyncio.CancelledError:
            raise
        except Exception as exc:  # Keep one bad connection from killing the server.
            self.log(f"connection_error {type(exc).__name__}: {exc}")
        finally:
            if task is not None:
                self._connections.discard(task)
            if not writer.is_closing():
                writer.close()
            try:
                await writer.wait_closed()
            except Exception:
                pass

    async def _dispatch(
        self,
        reader: asyncio.StreamReader,
        writer: asyncio.StreamWriter,
    ) -> None:
        try:
            head = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 10.0)
        except (asyncio.TimeoutError, asyncio.IncompleteReadError, asyncio.LimitOverrunError):
            return
        lines = head[:-4].split(b"\r\n")
        try:
            method, target, version = lines[0].decode("latin-1").split(" ")
        except (UnicodeDecodeError, ValueError):
            await self._send_json(writer, 400, {"detail": "请求行无效"})
            return
        if not version.startswith("HTTP/1."):
            await self._send_json(writer, 400, {"detail": "仅支持 HTTP/1.x"})
            return
        headers: dict[str, str] = {}
        for raw in lines[1:]:
            if b":" not in raw:
                continue
            name, value = raw.split(b":", 1)
            headers[name.decode("latin-1").strip().lower()] = value.decode("latin-1").strip()
        if headers.get("upgrade", "").lower() == "websocket":
            await self._serve_websocket(reader, writer, headers, target)
            return
        await self._serve_http(reader, writer, method, target, headers)

    async def _read_body(
        self,
        reader: asyncio.StreamReader,
        headers: dict[str, str],
    ) -> bytes:
        raw = headers.get("content-length", "0").strip() or "0"
        try:
            length = int(raw)
        except ValueError as exc:
            raise ValueError("Content-Length 无效") from exc
        if length < 0 or length > MAX_BODY_BYTES:
            raise ValueError("请求体过大")
        if length == 0:
            return b""
        return await asyncio.wait_for(reader.readexactly(length), 10.0)

    async def _serve_http(
        self,
        reader: asyncio.StreamReader,
        writer: asyncio.StreamWriter,
        method: str,
        target: str,
        headers: dict[str, str],
    ) -> None:
        split = urlsplit(target)
        route = split.path
        try:
            body = await self._read_body(reader, headers)
            if route == "/healthz" and method == "GET":
                await self._send_json(writer, 200, {"status": "ok", "synthetic": True})
            elif route == "/auth/public_key" and method == "GET":
                await self._send_json(
                    writer,
                    200,
                    {
                        "public_key": self._public_pem,
                        "algorithm": "rsa-oaep-sha256",
                        "key_id": "mock-key-1",
                    },
                )
            elif route == "/auth/login" and method == "POST":
                await self._login(writer, body)
            elif route == "/history/state" and method == "GET":
                await self._history_state(writer, split.query, headers)
            elif route == "/history" and method == "GET":
                await self._history_page(writer, split.query, headers)
            else:
                await self._send_json(writer, 404, {"detail": "未知接口"})
        except ValueError as exc:
            await self._send_json(writer, 400, {"detail": str(exc)})
        except asyncio.TimeoutError:
            await self._send_json(writer, 400, {"detail": "请求体读取超时"})

    async def _login(self, writer: asyncio.StreamWriter, body: bytes) -> None:
        try:
            payload = json.loads(body.decode("utf-8")) if body else {}
        except (UnicodeDecodeError, json.JSONDecodeError):
            await self._send_json(writer, 400, {"detail": "请求体不是有效 JSON"})
            return
        if not isinstance(payload, dict):
            await self._send_json(writer, 400, {"detail": "请求体不是 JSON 对象"})
            return
        username = payload.get("username")
        encoded = payload.get("password")
        if not isinstance(username, str) or not username or not isinstance(encoded, str) or not encoded:
            await self._send_json(writer, 400, {"detail": "用户名或密码缺失"})
            return
        account = self.accounts.get(username)
        if account is None:
            await self._reject_login(writer, username, "unknown_user")
            return
        try:
            ciphertext = base64.b64decode(encoded, validate=True)
        except (binascii.Error, ValueError):
            await self._reject_login(writer, username, "invalid_base64")
            return
        try:
            plaintext = self._private_key.decrypt(ciphertext, OAEP_PADDING)
        except ValueError:
            await self._reject_login(writer, username, "decrypt_failed")
            return
        try:
            password = plaintext.decode("utf-8")
        except UnicodeDecodeError:
            await self._reject_login(writer, username, "not_utf8")
            return
        if password != account.password:
            await self._reject_login(writer, username, "wrong_password")
            return
        login_token = "login-" + secrets.token_hex(16)
        message_token = "msg-" + secrets.token_hex(16)
        self.tokens[login_token] = username
        self.tokens[message_token] = username
        self.log(f"login_ok user={username}")
        await self._send_json(
            writer,
            200,
            {
                "user_id": username,
                "login_token": login_token,
                "message_token": message_token,
            },
        )

    async def _reject_login(
        self, writer: asyncio.StreamWriter, username: str, reason: str
    ) -> None:
        self.log(f"login_rejected user={username[:48]} reason={reason}")
        await self._send_json(writer, 401, {"detail": "用户名或密码错误"})

    def _account_for(self, headers: dict[str, str]) -> Account | None:
        value = headers.get("authorization", "")
        if not value.lower().startswith("bearer "):
            return None
        token = value[7:].strip()
        username = self.tokens.get(token)
        if username is None:
            return None
        return self.accounts.get(username)

    @staticmethod
    def _query_value(query: str, name: str, default: str = "") -> str:
        values = parse_qs(query, keep_blank_values=True).get(name)
        if not values:
            return default
        return values[0]

    async def _history_state(
        self,
        writer: asyncio.StreamWriter,
        query: str,
        headers: dict[str, str],
    ) -> None:
        account = self._account_for(headers)
        if account is None:
            await self._send_json(writer, 401, {"detail": "登录状态无效"})
            return
        character = self._query_value(query, "character_id").strip()
        if not character:
            await self._send_json(writer, 400, {"detail": "character_id 缺失"})
            return
        self.log(
            f"history_state user={account.username} character={character} "
            f"latest={account.latest_index()}"
        )
        await self._send_json(
            writer,
            200,
            {
                "user_id": account.user_id,
                "character_id": character,
                "history_epoch": HISTORY_EPOCH,
                "latest_index": account.latest_index(),
                "updated_at": iso_now(),
            },
        )

    async def _history_page(
        self,
        writer: asyncio.StreamWriter,
        query: str,
        headers: dict[str, str],
    ) -> None:
        account = self._account_for(headers)
        if account is None:
            await self._send_json(writer, 401, {"detail": "登录状态无效"})
            return
        version = self._query_value(query, "protocol_version")
        if version != str(PROTOCOL_VERSION):
            await self._send_json(writer, 400, {"detail": "protocol_version 必须为 2"})
            return
        character = self._query_value(query, "character_id").strip()
        epoch = self._query_value(query, "history_epoch").strip()
        if not character or not epoch:
            await self._send_json(writer, 400, {"detail": "character_id 或 history_epoch 缺失"})
            return
        if epoch != HISTORY_EPOCH:
            await self._send_json(writer, 409, {"detail": "history_epoch 已变化，请重新获取历史状态"})
            return
        direction = self._query_value(query, "direction", "desc")
        if direction not in ("asc", "desc"):
            await self._send_json(writer, 400, {"detail": "direction 无效"})
            return
        try:
            after = int(self._query_value(query, "after_index", "0"))
            limit = int(self._query_value(query, "limit", "30"))
            through_raw = self._query_value(query, "through_index")
            through = int(through_raw) if through_raw else None
        except ValueError:
            await self._send_json(writer, 400, {"detail": "分页参数不是整数"})
            return
        if after < 0 or limit < 1:
            await self._send_json(writer, 400, {"detail": "分页参数超出范围"})
            return
        limit = min(limit, 200)
        if through is not None and through < after:
            through = after
        page = self._build_page(account, after, through, limit, direction)
        self.log(
            f"history_page user={account.username} direction={direction} "
            f"after={after} through={through} items={len(page['items'])}"
        )
        page.update(
            {
                "user_id": account.user_id,
                "character_id": character,
                "history_epoch": HISTORY_EPOCH,
            }
        )
        await self._send_json(writer, 200, page)

    @staticmethod
    def _build_page(
        account: Account,
        after: int,
        through: int | None,
        limit: int,
        direction: str,
    ) -> dict[str, Any]:
        latest = account.latest_index()
        window = [
            item
            for item in account.items
            if item["index"] > after and (through is None or item["index"] <= through)
        ]
        if direction == "asc":
            selected = window[:limit]
            if selected:
                covered_after = after
                covered_through = int(selected[-1]["index"])
                has_more = covered_through < (through if through is not None else latest)
            else:
                covered_after = after
                covered_through = through if through is not None else after
                has_more = False
        else:
            selected = window[-limit:]
            if selected:
                covered_after = int(selected[0]["index"]) - 1
                covered_through = int(selected[-1]["index"])
                has_more = covered_after > after
            else:
                covered_after = after
                covered_through = through if through is not None else after
                has_more = False
        return {
            "items": selected,
            "covered_range": {
                "after_index": covered_after,
                "through_index": covered_through,
            },
            "has_more": has_more,
            "next_boundary": covered_after if has_more else None,
            "snapshot_latest_index": latest,
        }

    async def _serve_websocket(
        self,
        reader: asyncio.StreamReader,
        writer: asyncio.StreamWriter,
        headers: dict[str, str],
        target: str,
    ) -> None:
        if urlsplit(target).path != "/chat_ws":
            await self._send_json(writer, 404, {"detail": "未知 WebSocket 路径"})
            return
        key = headers.get("sec-websocket-key", "")
        if not key:
            await self._send_json(writer, 400, {"detail": "缺少 Sec-WebSocket-Key"})
            return
        accept = base64.b64encode(
            hashlib.sha1((key + WS_GUID).encode("ascii")).digest()
        ).decode("ascii")
        writer.write(
            (
                "HTTP/1.1 101 Switching Protocols\r\n"
                "Upgrade: websocket\r\n"
                "Connection: Upgrade\r\n"
                f"Sec-WebSocket-Accept: {accept}\r\n"
                "\r\n"
            ).encode("ascii")
        )
        await writer.drain()
        await WsConnection(self, reader, writer).run()

    async def _send_json(
        self,
        writer: asyncio.StreamWriter,
        status: int,
        payload: dict[str, Any],
    ) -> None:
        body = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        head = (
            f"HTTP/1.1 {status} {REASONS.get(status, 'OK')}\r\n"
            "Content-Type: application/json; charset=utf-8\r\n"
            f"Content-Length: {len(body)}\r\n"
            "Cache-Control: no-store\r\n"
            "Connection: close\r\n"
            "\r\n"
        ).encode("ascii")
        writer.write(head + body)
        await writer.drain()


class WsConnection:
    """Minimal RFC 6455 server side: text frames, ping/pong and close."""

    def __init__(
        self,
        server: MockChatServer,
        reader: asyncio.StreamReader,
        writer: asyncio.StreamWriter,
    ) -> None:
        self.server = server
        self.reader = reader
        self.writer = writer
        self.account: Account | None = None
        self.ready = False
        self.closed = False
        self.interaction_id = "interaction-" + secrets.token_hex(8)

    async def run(self) -> None:
        await self.send_envelope(
            "system_ready",
            {"message": "合成聊天服务已就绪", "require_auth_before_chat": True},
        )
        buffer = b""
        fragment_opcode: int | None = None
        while not self.closed:
            fin, opcode, payload = await self.read_frame()
            if opcode == 0x8:
                await self._reply_close(payload)
                return
            if opcode == 0x9:
                await self.send_frame(0xA, payload)
                continue
            if opcode == 0xA:
                continue
            if opcode in (0x1, 0x2):
                buffer = payload
                fragment_opcode = opcode
            elif opcode == 0x0:
                if fragment_opcode is None:
                    continue
                buffer += payload
            else:
                continue
            if len(buffer) > MAX_FRAME_BYTES:
                await self._close_with(1009, "message too big")
                return
            if not fin:
                continue
            message = buffer.decode("utf-8", "replace")
            buffer = b""
            fragment_opcode = None
            await self.handle_message(message)

    async def read_frame(self) -> tuple[bool, int, bytes]:
        head = await self.reader.readexactly(2)
        first, second = head[0], head[1]
        fin = bool(first & 0x80)
        opcode = first & 0x0F
        masked = bool(second & 0x80)
        length = second & 0x7F
        if length == 126:
            length = int.from_bytes(await self.reader.readexactly(2), "big")
        elif length == 127:
            length = int.from_bytes(await self.reader.readexactly(8), "big")
        if length > MAX_FRAME_BYTES:
            raise ConnectionError("frame too large")
        mask = await self.reader.readexactly(4) if masked else b""
        data = await self.reader.readexactly(length) if length else b""
        if masked and data:
            data = bytes(byte ^ mask[index % 4] for index, byte in enumerate(data))
        return fin, opcode, data

    async def send_frame(self, opcode: int, payload: bytes) -> None:
        header = bytearray([0x80 | opcode])
        length = len(payload)
        if length < 126:
            header.append(length)
        elif length < 65536:
            header.append(126)
            header.extend(length.to_bytes(2, "big"))
        else:
            header.append(127)
            header.extend(length.to_bytes(8, "big"))
        self.writer.write(bytes(header) + payload)
        await self.writer.drain()

    async def send_envelope(
        self,
        kind: str,
        payload: dict[str, Any],
        reply_to: str | None = None,
    ) -> None:
        data = json.dumps(envelope(kind, payload, reply_to), ensure_ascii=False).encode("utf-8")
        await self.send_frame(0x1, data)

    async def handle_message(self, message: str) -> None:
        try:
            frame = json.loads(message)
        except json.JSONDecodeError:
            self.server.log("ws_bad_json")
            return
        if not isinstance(frame, dict):
            return
        kind = frame.get("type")
        payload = frame.get("payload")
        if not isinstance(payload, dict):
            payload = {}
        raw_reply = frame.get("client_msg_id")
        reply_to = raw_reply if isinstance(raw_reply, str) else ""
        if kind == "user_auth":
            await self._on_auth(payload, reply_to)
        elif kind == "user_text":
            await self._on_text(payload, reply_to)
        elif kind == "hb_ping":
            await self.send_envelope(
                "hb_pong",
                {"ping_id": payload.get("ping_id"), "server_ts": now_ms()},
                reply_to,
            )
        else:
            self.server.log(f"ws_ignored type={kind}")

    async def _on_auth(self, payload: dict[str, Any], reply_to: str) -> None:
        if self.account is not None:
            return
        username = payload.get("username")
        token = payload.get("token")
        capabilities = payload.get("capabilities")
        account = self.server.accounts.get(username) if isinstance(username, str) else None
        if (
            account is None
            or not isinstance(token, str)
            or self.server.tokens.get(token) != account.username
        ):
            await self._auth_error("INVALID_TOKEN", "登录状态无效或已过期", reply_to)
            return
        if capabilities != ["negative_ack_v1"]:
            await self._auth_error(
                "UNSUPPORTED_CAPABILITIES",
                "本合成服务仅支持 negative_ack_v1",
                reply_to,
            )
            return
        self.account = account
        account.ws_connections += 1
        if account.ws_connections >= 2 and not account.offline_injected:
            item = account.append("agent", "你离线期间的合成消息：欢迎回来。")
            account.offline_injected = True
            self.server.log(
                f"ws_offline_injected user={account.username} index={item['index']}"
            )
        await self.send_envelope(
            "auth_ok",
            {"message": "认证成功", "capabilities": ["negative_ack_v1"]},
            reply_to,
        )
        await self.send_envelope(
            "chat.ready",
            {
                "character_id": CHARACTER_ID,
                "interaction_id": self.interaction_id,
                "schema_version": 1,
            },
        )
        self.ready = True
        self.server.log(
            f"ws_auth_ok user={account.username} capabilities=negative_ack_v1"
        )

    async def _auth_error(self, code: str, message: str, reply_to: str) -> None:
        await self.send_envelope(
            "auth_error",
            {"code": code, "message": message, "retryable": False},
            reply_to,
        )
        self.server.log(f"ws_auth_rejected code={code}")
        # Let the client drain the auth_error frame before the TCP close, so the
        # permanent rejection code is observable rather than racing the close.
        await asyncio.sleep(0.15)
        await self._close_with(AUTH_CLOSE_CODE, "auth rejected")
        self.closed = True

    async def _on_text(self, payload: dict[str, Any], reply_to: str) -> None:
        if not self.ready or self.account is None:
            await self.send_envelope(
                "auth_error",
                {"code": "NOT_AUTHENTICATED", "message": "请先完成认证", "retryable": False},
                reply_to,
            )
            return
        message = payload.get("message")
        if (
            not isinstance(message, str)
            or not message.strip()
            or len(message) > MAX_TEXT_LENGTH
        ):
            await self._negative_ack(reply_to, "INVALID_MESSAGE", False)
            return
        text = message.strip()
        if text == NEGATIVE_ACK_TRIGGER:
            self.server.log(f"ws_negative_ack user={self.account.username}")
            await self._negative_ack(reply_to, "RATE_LIMITED", True)
            return
        request_id = payload.get("client_request_id")
        client_request_id = request_id if isinstance(request_id, str) else ""
        account = self.account
        user_item = account.append("user", text, client_request_id)
        await self.send_envelope(
            "server_ack",
            {
                "ok": True,
                "message": "已接收",
                "message_uuid": user_item["uuid"],
                "index": user_item["index"],
                "history_epoch": HISTORY_EPOCH,
                "client_request_id": client_request_id,
                "duplicate": False,
            },
            reply_to,
        )
        await self.send_envelope(
            "message.committed",
            self._committed_payload(account, user_item),
        )
        reply_text = f"合成回复：已收到「{text[:80]}」。"
        agent_item = account.append("agent", reply_text)
        await self.send_envelope(
            "message.committed",
            self._committed_payload(account, agent_item),
        )
        self.server.log(
            f"ws_text user={account.username} index={agent_item['index']}"
        )

    async def _negative_ack(self, reply_to: str, code: str, retryable: bool) -> None:
        await self.send_envelope(
            "server_ack",
            {
                "ok": False,
                "message": "合成服务拒绝了这条消息",
                "code": code,
                "retryable": retryable,
                "duplicate": False,
                "client_request_id": "",
                "message_uuid": "",
                "index": 0,
                "history_epoch": HISTORY_EPOCH,
            },
            reply_to,
        )

    def _committed_payload(self, account: Account, item: dict[str, Any]) -> dict[str, Any]:
        return {
            "user_id": account.user_id,
            "character_id": CHARACTER_ID,
            "history_epoch": HISTORY_EPOCH,
            "latest_index": account.latest_index(),
            "event_type": "message.committed",
            "item": item,
        }

    async def _reply_close(self, payload: bytes) -> None:
        code = 1000
        if len(payload) >= 2:
            code = int.from_bytes(payload[:2], "big")
        await self._close_with(code, "")

    async def _close_with(self, code: int, reason: str) -> None:
        body = code.to_bytes(2, "big") + reason.encode("utf-8")[:120]
        try:
            await self.send_frame(0x8, body)
        except (ConnectionError, RuntimeError):
            pass


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="TEST-ONLY synthetic chat.v1 server for the Godot mobile client.",
    )
    parser.add_argument("--host", default="127.0.0.1", help="Bind address (default: 127.0.0.1).")
    parser.add_argument("--port", type=int, default=8765, help="Bind port; 0 picks a free port.")
    parser.add_argument(
        "--ready-file",
        type=Path,
        default=None,
        help="Write {port, address, ws_path} JSON here once listening.",
    )
    parser.add_argument(
        "--account",
        action="append",
        default=None,
        metavar="USER:PASSWORD",
        help="Add another synthetic account (repeatable).",
    )
    parser.add_argument("--quiet", action="store_true", help="Suppress per-request log lines.")
    parser.add_argument(
        "--run-seconds",
        type=float,
        default=None,
        help="Stop automatically after N seconds (smoke tests).",
    )
    return parser.parse_args(argv)


def build_accounts(overrides: list[str] | None) -> list[Account]:
    accounts: dict[str, Account] = {
        username: Account(username, password) for username, password in DEFAULT_ACCOUNTS
    }
    for raw in overrides or []:
        username, separator, password = raw.partition(":")
        if not separator or not username or not password:
            raise SystemExit(f"--account 需要 USER:PASSWORD 形式：{raw!r}")
        accounts[username] = Account(username, password)
    return list(accounts.values())


async def run_server(server: MockChatServer, args: argparse.Namespace) -> int:
    port = await server.start()
    if args.ready_file is not None:
        payload = {
            "port": port,
            "address": f"http://127.0.0.1:{port}",
            "ws_path": "/chat_ws",
        }
        args.ready_file.write_text(
            json.dumps(payload, ensure_ascii=False) + "\n", encoding="utf-8"
        )
    server.print_banner()
    loop = asyncio.get_running_loop()
    stop = asyncio.Event()

    def _request_stop(*_: Any) -> None:
        loop.call_soon_threadsafe(stop.set)

    installed: dict[int, Any] = {}
    for name in ("SIGINT", "SIGTERM"):
        sig = getattr(signal, name, None)
        if sig is None:
            continue
        try:
            installed[sig] = signal.signal(sig, _request_stop)
        except (ValueError, OSError):
            continue
    try:
        if args.run_seconds is not None:
            try:
                await asyncio.wait_for(stop.wait(), timeout=args.run_seconds)
            except asyncio.TimeoutError:
                pass
        else:
            await stop.wait()
    finally:
        for sig, handler in installed.items():
            try:
                signal.signal(sig, handler)
            except (ValueError, OSError):
                pass
        await server.close()
    return 0


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    server = MockChatServer(args.host, args.port, build_accounts(args.account), args.quiet)
    try:
        return asyncio.run(run_server(server, args))
    except KeyboardInterrupt:
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
