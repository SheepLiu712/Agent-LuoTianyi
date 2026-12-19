"""Fixture self-checks (--integration launches the real CLI on loopback ports)."""

from __future__ import annotations

import base64
import hashlib
import http.client
import io
import json
import os
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any, Callable

sys.dont_write_bytecode = True

from protocol import frame, mgf1, read_frame, websocket_accept, xor_bytes
from server import FixtureState, encode_json, sse_chunks
from tls_certs import generate_certificates


def encrypt(state: FixtureState, password: str, key_id: str = "fixture-key-1") -> str:
    _, modulus, exponent, _ = state.keys[key_id]
    size = (modulus.bit_length() + 7) // 8
    plain = password.encode("utf-8")
    seed = bytes(range(32))
    data = hashlib.sha256(b"").digest() + b"\x00" * (size - len(plain) - 66) + b"\x01" + plain
    masked_data = xor_bytes(data, mgf1(seed, size - 33))
    masked_seed = xor_bytes(seed, mgf1(masked_data, 32))
    block = b"\x00" + masked_seed + masked_data
    cipher = pow(int.from_bytes(block, "big"), exponent, modulus).to_bytes(size, "big")
    return base64.b64encode(cipher).decode("ascii")


def check(name: str, action: Callable[[], None]) -> bool:
    try:
        action()
    except Exception as error:
        print(f"FAIL {name}: {type(error).__name__}: {error}", flush=True)
        return False
    print("PASS " + name, flush=True)
    return True


def account_checks(state: FixtureState) -> None:
    password = "密码-测试🔐"
    state.configure({"password": password})
    payload = {"username": "tester", "password": encrypt(state, password)}
    status, result = state.authenticate("login", payload)
    assert status == 200 and result["message_token"] == "fixture-message-token"
    assert state.authenticate("login", {**payload, "username": "wrong"})[0] == 401
    invalid = state.authenticate("login", {**payload, "password": "broken"})
    assert invalid[1]["detail"]["code"] == "PASSWORD_DECRYPT_FAILED"
    cipher = encrypt(state, "wrong")
    assert state.authenticate("login", {**payload, "password": cipher})[0] == 401
    state.configure({"rotate_once": True})
    assert state.authenticate("login", payload)[0] == 400
    assert state.public_key()["key_id"] == "fixture-key-2"
    assert state.authenticate("login", payload)[0] == 400
    payload["password"] = encrypt(state, password, "fixture-key-2")
    assert state.authenticate("login", payload)[0] == 200
    assert state.authenticate("auto_login", {"username": "tester", "token": "fixture-login-token"})[0] == 200
    assert state.authenticate("register", {**payload, "invite_code": "fixture-invite"})[0] == 200
    assert state.authenticate("reset_account", {"new_username": "tester", "new_password": payload["password"],
                                                "invite_code": "fixture-invite"})[0] == 200
    state.reset()


def history_checks(state: FixtureState) -> None:
    query = {"protocol_version": ["2"], "history_epoch": ["fixture-epoch-1"], "after_index": ["0"],
             "through_index": ["3"], "limit": ["2"], "direction": ["desc"]}
    status, page = state.history("/history", query)
    assert status == 200 and [item["index"] for item in page["items"]] == [2, 3]
    assert page["covered_range"] == {"after_index": 1, "through_index": 3}
    assert page["has_more"] is True and page["next_boundary"] == 1
    query["through_index"] = ["1"]
    page = state.history("/history", query)[1]
    assert page["covered_range"]["after_index"] == 0 and not page["has_more"]
    query["history_epoch"] = ["stale"]
    assert state.history("/history", query)[0] == 409
    assert state.medium("fixture-media", "user_audio")[0].startswith(b"RIFF")
    assert state.medium("missing", "image")[0] == b""


def framing_checks() -> None:
    assert websocket_accept("dGhlIHNhbXBsZSBub25jZQ==") == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
    for length in (0, 125, 126, 65535, 65536, 100000):
        payload = bytes(index % 251 for index in range(length))
        assert read_frame(io.BytesIO(frame(payload, mask=b"1234")))[2] == payload
        assert read_frame(io.BytesIO(frame(payload)), require_mask=False)[2] == payload
    for invalid in (frame(b"unmasked"), frame(b"x" * 126, 9, mask=b"1234"),
                    frame(b"x", 9, final=False, mask=b"1234")):
        try:
            read_frame(io.BytesIO(invalid))
        except ValueError:
            continue
        raise AssertionError("accepted invalid frame")


def business_checks(state: FixtureState) -> None:
    auth = {"type": "user_auth", "payload": {"username": "tester", "token": "fixture-message-token"}}
    assert [event["type"] for event in state.websocket_events(auth)] == ["auth_ok", "chat.ready"]
    packet = {"type": "user_text", "client_msg_id": "self-message", "payload": {"message": "hello"}}
    events = state.websocket_events(packet)
    assert events[0]["reply_to"] == "self-message" and events[1]["type"] == "message.committed"
    assert state.websocket_events(packet)[0]["payload"]["duplicate"] is True
    state.configure({"ws_scenario": "nack"})
    assert state.websocket_events(packet)[0]["payload"]["ok"] is False
    assert state.websocket_events(packet)[1]["type"] == "server_nack"
    state.configure({"ws_scenario": "processing_failed"})
    assert state.websocket_events(packet)[1]["type"] == "message.processing_failed"
    state.configure({"ws_scenario": "changed"})
    assert state.websocket_events(packet)[2]["type"] == "history.changed"
    state.reset()


def sse_checks() -> None:
    chunks = sse_chunks()
    try:
        chunks[0].decode("utf-8")
    except UnicodeDecodeError:
        pass
    else:
        raise AssertionError("UTF-8 boundary was not split")
    body = b"".join(chunks).decode("utf-8")
    assert "你好" in body and "世界🌍" in body and '"total_tokens":7' in body
    assert body.endswith("data: [DONE]\n\n")
    assert b"event: error" in b"".join(sse_chunks("error"))
    assert not b"".join(sse_chunks("truncated")).endswith(b"\n\n")


def socketpair_checks() -> None:
    reader, writer = socket.socketpair()
    try:
        writer.sendall(frame(b"ping", 9, mask=b"test"))
        with reader.makefile("rb", buffering=0) as stream:
            assert read_frame(stream) == (True, 9, b"ping")
    finally:
        reader.close()
        writer.close()


def run_self_tests() -> int:
    with tempfile.TemporaryDirectory(prefix="fixture-self-check-") as scratch:
        paths = generate_certificates(scratch)
        state = FixtureState(paths)
        cases = [("account_unicode_rotation_errors", lambda: account_checks(state)),
                 ("history_v2_epoch_media", lambda: history_checks(state)),
                 ("rfc6455_mask_lengths_accept", framing_checks),
                 ("websocket_business_receipts", lambda: business_checks(state)),
                 ("sse_utf8_usage_error_truncation", sse_checks), ("temporary_socketpair", socketpair_checks)]
        results = [check(name, action) for name, action in cases]
    return 0 if all(results) else 1


class Integration:
    def __init__(self, directory: str) -> None:
        self.directory = Path(directory)
        self.process = subprocess.Popen(
            [sys.executable, "-B", str(Path(__file__).with_name("server.py")), "--port", "0", "--tls-port", "0",
             "--state-dir", directory], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, encoding="utf-8",
        )
        assert self.process.stdout is not None
        ca_line = self.process.stdout.readline().strip()
        ready_line = self.process.stdout.readline().strip()
        assert ca_line.startswith("CA=") and ready_line.startswith("READY "), (ca_line, ready_line)
        self.ca = ca_line.removeprefix("CA=")
        self.ports = {key: int(value) for key, value in (part.split("=", 1) for part in ready_line.split()[1:])}
        self.connection = http.client.HTTPConnection("127.0.0.1", self.ports["http"], timeout=5)
        self.state = FixtureState({"key": self.directory / "server-key.pem",
                                   "untrusted_key": self.directory / "untrusted-key.pem"})
        self.sockets: list[socket.socket] = []

    def request(self, method: str, path: str, payload: dict[str, Any] | None = None,
                chunked: bool = False) -> tuple[int, Any]:
        body = encode_json(payload) if payload is not None else None
        headers = {"Authorization": "Bearer fixture-message-token", "Content-Type": "application/json"}
        if chunked:
            headers["Transfer-Encoding"] = "chunked"
            self.connection.request(method, path, [body], headers, encode_chunked=True)
        else:
            self.connection.request(method, path, body, headers)
        response = self.connection.getresponse()
        raw = response.read()
        value = json.loads(raw) if "json" in response.getheader("Content-Type", "") else raw
        return response.status, value

    def configure(self, **kwargs: Any) -> None:
        assert self.request("POST", "/__fixture__/config", kwargs)[0] == 200

    def http_accounts(self) -> None:
        public_key = self.request("GET", "/auth/public_key")[1]
        assert public_key["public_key"].startswith("-----BEGIN PUBLIC KEY-----")
        self.configure(password="密码-测试🔐")
        body = {"username": "tester", "password": encrypt(self.state, "密码-测试🔐")}
        assert self.request("POST", "/auth/login", body, chunked=True)[0] == 200
        assert self.request("POST", "/auth/login", {**body, "username": "wrong"})[0] == 401
        self.configure(rotate_once=True)
        assert self.request("POST", "/auth/login", body)[1]["detail"]["code"] == "PASSWORD_DECRYPT_FAILED"
        assert self.request("GET", "/auth/public_key")[1]["key_id"] == "fixture-key-2"
        assert self.request("POST", "/auth/login", body)[0] == 400
        body["password"] = encrypt(self.state, "密码-测试🔐", "fixture-key-2")
        assert self.request("POST", "/auth/login", body)[0] == 200
        self.configure(http_status=503)
        assert self.request("GET", "/auth/public_key")[1]["detail"]["code"] == "SYSTEM_RUNTIME_NOT_READY"
        self.configure(http_status=0)

    def history_media(self) -> None:
        summary = self.request("GET", "/history/state?character_id=luotianyi")[1]
        assert summary["latest_index"] == 3 and summary["history_epoch"] == "fixture-epoch-1"
        path = "/history?protocol_version=2&history_epoch=fixture-epoch-1&after_index=0&through_index=3&limit=2"
        assert self.request("GET", path)[1]["next_boundary"] == 1
        assert self.request("GET", path.replace("fixture-epoch-1", "wrong"))[0] == 409
        payload = {"character_id": "luotianyi", "history_epoch": "fixture-epoch-1", "items": [
            {"message_uuid": "fixture-media", "purpose": "user_audio"},
            {"message_uuid": "missing", "purpose": "image"}]}
        items = self.request("POST", "/media/status", payload)[1]["items"]
        assert items[0]["available"] and not items[1]["available"]
        path = "/media/messages/fixture-media/user_audio?history_epoch=fixture-epoch-1"
        assert self.request("GET", path)[1].startswith(b"RIFF")
        assert self.request("GET", path.replace("fixture-media", "missing"))[0] == 404
        assert self.request("GET", path.replace("fixture-epoch-1", "wrong"))[0] == 409

    def websocket(self) -> tuple[socket.socket, Any]:
        connection = socket.create_connection(("127.0.0.1", self.ports["ws"]), timeout=5)
        self.sockets.append(connection)
        key = base64.b64encode(bytes(range(16))).decode("ascii")
        connection.sendall(("GET /chat_ws HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\n"
                            "Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\n"
                            f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Protocol: fixture.v1\r\n\r\n").encode())
        stream = connection.makefile("rb", buffering=0)
        assert b"101" in stream.readline()
        headers: dict[str, str] = {}
        while True:
            line = stream.readline()
            if line == b"\r\n":
                break
            name, value = line.decode().split(":", 1)
            headers[name.lower()] = value.strip()
        assert headers["sec-websocket-accept"] == websocket_accept(key)
        assert headers["sec-websocket-protocol"] == "fixture.v1"
        return connection, stream

    def receive_event(self, stream: Any) -> dict[str, Any]:
        output = bytearray()
        while True:
            final, opcode, data = read_frame(stream, require_mask=False)
            assert opcode in (0, 1)
            output.extend(data)
            if final:
                return json.loads(output)

    def ws_contract(self) -> None:
        self.configure(ws_fragment_bytes=7)
        connection, stream = self.websocket()
        auth = encode_json({"type": "user_auth", "payload": {
            "username": "tester", "token": "fixture-message-token", "capabilities": ["negative_ack_v1"]}})
        connection.sendall(frame(auth[:19], final=False, mask=b"test") + frame(b"probe", 9, mask=b"test")
                           + frame(auth[19:], opcode=0, mask=b"test"))
        assert read_frame(stream, require_mask=False)[1:] == (10, b"probe")
        assert self.receive_event(stream)["type"] == "auth_ok"
        assert self.receive_event(stream)["payload"]["schema_version"] == 1
        packet = {"type": "user_text", "client_msg_id": "integration-message", "payload": {"message": "x" * 70000}}
        connection.sendall(frame(encode_json(packet), mask=b"test"))
        assert self.receive_event(stream)["reply_to"] == "integration-message"
        assert len(self.receive_event(stream)["payload"]["item"]["content"]) == 70000
        connection.sendall(frame(encode_json({"type": "hb_ping", "payload": {"ping_id": 17}}), mask=b"test"))
        assert self.receive_event(stream)["payload"]["ping_id"] == 17
        self.configure(ws_scenario="nack")
        connection.sendall(frame(encode_json(packet), mask=b"test"))
        assert self.receive_event(stream)["payload"]["ok"] is False
        assert self.receive_event(stream)["type"] == "server_nack"
        self.configure(ws_scenario="processing_failed")
        connection.sendall(frame(encode_json(packet), mask=b"test"))
        self.receive_event(stream)
        assert self.receive_event(stream)["type"] == "message.processing_failed"
        self.configure(ws_scenario="changed")
        connection.sendall(frame(encode_json(packet), mask=b"test"))
        self.receive_event(stream)
        self.receive_event(stream)
        assert self.receive_event(stream)["type"] == "history.changed"
        connection.sendall(frame(struct.pack("!H", 1000), opcode=8, mask=b"test"))
        assert read_frame(stream, require_mask=False)[1:] == (8, struct.pack("!H", 1000))
        stream.close()
        connection.close()
        for code in (1013, 1008):
            self.configure(ws_scenario=f"close_{code}")
            connection, stream = self.websocket()
            connection.sendall(frame(auth, mask=b"test"))
            assert struct.unpack("!H", read_frame(stream, require_mask=False)[2][:2])[0] == code
            stream.close()
            connection.close()
        self.configure(ws_scenario="normal", ws_fragment_bytes=0)

    def sse_contract(self) -> None:
        for scenario, expected in (("normal", "[DONE]"), ("error", "event: error"),
                                   ("truncated", 'data: {"delta":')):
            self.configure(sse_scenario=scenario)
            status, body = self.request("POST", "/v1/chat/completions", {"model": "fixture", "stream": True,
                                                                                 "messages": []})
            assert status == 200 and expected in body.decode("utf-8")
        self.configure(sse_scenario="slow")
        connection = http.client.HTTPConnection("127.0.0.1", self.ports["http"], timeout=5)
        connection.request("POST", "/chat/completions", b"{}", {"Content-Type": "application/json"})
        response = connection.getresponse()
        assert response.read(1) == b"d"
        assert connection.sock is not None
        connection.sock.shutdown(socket.SHUT_RDWR)
        response.close()
        connection.close()
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if self.request("GET", "/__fixture__/state")[1]["counters"]["sse_cancelled"]:
                break
            time.sleep(0.05)
        else:
            raise AssertionError("cancelled SSE connection was not observed")
        self.configure(sse_scenario="normal")

    def tls_contract(self) -> None:
        context = ssl.create_default_context(cafile=self.ca)
        connection = http.client.HTTPSConnection("127.0.0.1", self.ports["tls"], context=context, timeout=5)
        connection.request("GET", "/auth/public_key")
        response = connection.getresponse()
        assert response.status == 200 and json.loads(response.read())["public_key"]
        connection.close()
        untrusted = http.client.HTTPSConnection("127.0.0.1", self.ports["untrusted_tls"], context=context, timeout=5)
        try:
            untrusted.request("GET", "/auth/public_key")
        except ssl.SSLCertVerificationError:
            pass
        else:
            raise AssertionError("untrusted fixture unexpectedly verified")
        finally:
            untrusted.close()

    def close(self) -> None:
        self.connection.close()
        for connection in self.sockets:
            connection.close()
        if self.process.stdin is not None:
            self.process.stdin.close()
        self.process.wait(timeout=10)
        assert self.process.returncode == 0, self.process.stderr.read() if self.process.stderr else ""
        for port in set(self.ports.values()):
            with socket.socket() as probe:
                probe.settimeout(0.3)
                assert probe.connect_ex(("127.0.0.1", port)) != 0, f"port {port} still listens"
        if os.name == "nt":
            output = subprocess.run(["netstat", "-ano", "-p", "tcp"], capture_output=True, text=True, check=True).stdout
            for line in output.splitlines():
                parts = line.split()
                if len(parts) >= 4 and parts[0] == "TCP" and parts[3] == "LISTENING":
                    assert int(parts[1].rsplit(":", 1)[1]) not in self.ports.values(), line
        print("PASS stdin_eof_exit_zero_ports_released_netstat", flush=True)
        if self.process.stdout is not None:
            assert not self.process.stdout.read(), "unexpected stdout after READY"
        if self.process.stderr is not None:
            assert not self.process.stderr.read(), "unexpected fixture stderr"


def run_integration() -> int:
    results: list[bool] = []
    with tempfile.TemporaryDirectory(prefix="fixture-integration-") as scratch:
        fixture = Integration(scratch)
        try:
            for name, action in (("live_http_unicode_login_rotation_chunked_keepalive", fixture.http_accounts),
                                 ("live_history_media_409_404", fixture.history_media),
                                 ("live_ws_fragment_large_ping_ack_nack_close", fixture.ws_contract),
                                 ("live_sse_utf8_usage_error_cancel", fixture.sse_contract),
                                 ("live_tls_trusted_untrusted", fixture.tls_contract)):
                results.append(check(name, action))
        finally:
            results.append(check("live_shutdown", fixture.close))
    return 0 if all(results) else 1


if __name__ == "__main__":
    raise SystemExit(run_integration() if "--integration" in sys.argv else run_self_tests())
