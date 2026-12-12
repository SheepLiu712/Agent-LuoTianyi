"""Live loopback integration for the Godot mobile chat.v1 client.

Two layers, both against ``scripts/mock_chat_server.py`` (TEST ONLY, synthetic
data, in-memory key):

* pytest talks to the real HTTP endpoints directly: OAEP login decryption,
  stable UUID identity and protocol v2 pagination.
* with ``GODOT_BIN`` set, pytest starts the real Godot headless client
  (``tests/integration/live_ws_runner.gd``), which drives the production
  HttpClient, HistoryApi, ChatSocket and ChatTimeline through a real
  WebSocketPeer handshake, ACKs, replies, a dropped socket and reconnect.

The mock never receives production data or credentials, and no token is
printed by either side. Set ``GODOT_BIN`` (and ``MOCK_PYTHON`` to override the
interpreter) to run the Godot layer; it is skipped otherwise.
"""

from __future__ import annotations

import base64
import json
import os
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
import uuid
from pathlib import Path
from types import SimpleNamespace

import pytest
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding

PROJECT_DIR = Path(__file__).resolve().parents[2]
REPO_ROOT = PROJECT_DIR.parent
MOCK_SCRIPT = PROJECT_DIR / "scripts" / "mock_chat_server.py"
RUNNER_SCRIPT = "res://tests/integration/live_ws_runner.gd"
LOGIN_RUNNER_SCRIPT = "res://tests/integration/live_login_runner.gd"
CHARACTER_ID = "tianyi-mock"
PAGE_LIMIT = 30

OAEP = padding.OAEP(
    mgf=padding.MGF1(algorithm=hashes.SHA256()),
    algorithm=hashes.SHA256(),
    label=None,
)

TEST_ACCOUNT = ("test-user", "测试口令·洛天依☆")
UNICODE_ACCOUNT = ("test-android", "洛天依 移动端 ☆ 密码")

# Corpus the Android probe sends through the Java OAEP branch; the mock must
# decrypt every one of these (multi-byte CJK, emoji, quotes and a newline).
PROBE_CASES = (
    ("probe-cjk", "洛天依 移动端 ☆ 密码"),
    ("probe-emoji", "😺「合成」·第二行\n第三行"),
    ("probe-ascii", "ASCII-only passphrase 42"),
)


class OutputCollector:
    """Drain the mock's stdout on a thread so pipe buffers never block it."""

    def __init__(self, stream) -> None:
        self._stream = stream
        self._lines: list[str] = []
        self._lock = threading.Lock()
        self._thread = threading.Thread(target=self._pump, daemon=True)
        self._thread.start()

    def _pump(self) -> None:
        for line in self._stream:
            with self._lock:
                self._lines.append(line.rstrip())

    def text(self) -> str:
        self._thread.join(timeout=2)
        with self._lock:
            return "\n".join(self._lines)


@pytest.fixture(scope="module")
def mock_server(tmp_path_factory):
    ready_file = tmp_path_factory.mktemp("mock-chat") / "ready.json"
    environment = os.environ.copy()
    environment["PYTHONUTF8"] = "1"
    environment["PYTHONIOENCODING"] = "utf-8"
    command = [
        sys.executable,
        str(MOCK_SCRIPT),
        "--host",
        "127.0.0.1",
        "--port",
        "0",
        "--ready-file",
        str(ready_file),
    ]
    for username, password in PROBE_CASES:
        command.extend(["--account", f"{username}:{password}"])
    process = subprocess.Popen(
        command,
        cwd=str(REPO_ROOT),
        env=environment,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    assert process.stdout is not None
    collector = OutputCollector(process.stdout)
    deadline = time.time() + 20
    address = ""
    while time.time() < deadline:
        if process.poll() is not None:
            break
        if ready_file.exists():
            try:
                payload = json.loads(ready_file.read_text(encoding="utf-8"))
            except (OSError, json.JSONDecodeError):
                payload = {}
            address = str(payload.get("address", ""))
            if address:
                break
        time.sleep(0.05)
    if not address:
        process.terminate()
        try:
            process.communicate(timeout=10)
        except subprocess.TimeoutExpired:
            process.kill()
            process.communicate()
        pytest.fail(f"mock 服务未就绪：\n{collector.text()}")
    yield SimpleNamespace(address=address, process=process, output=collector)
    process.terminate()
    try:
        process.communicate(timeout=10)
    except subprocess.TimeoutExpired:
        process.kill()
        process.communicate()


def request_json(
    address: str,
    method: str,
    path: str,
    payload: dict | None = None,
    token: str = "",
) -> tuple[int, dict]:
    data = None
    if payload is not None:
        data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    request = urllib.request.Request(address + path, data=data, method=method)
    if data is not None:
        request.add_header("Content-Type", "application/json")
    if token:
        request.add_header("Authorization", f"Bearer {token}")
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with opener.open(request, timeout=10) as response:
            return response.status, json.loads(response.read().decode("utf-8"))
    except urllib.error.HTTPError as error:
        body = error.read().decode("utf-8")
        return error.code, json.loads(body) if body else {}


def login(address: str, username: str, password: str) -> tuple[int, dict]:
    status, key_payload = request_json(address, "GET", "/auth/public_key")
    assert status == 200, key_payload
    public_key = serialization.load_pem_public_key(key_payload["public_key"].encode("ascii"))
    ciphertext = public_key.encrypt(password.encode("utf-8"), OAEP)
    return request_json(
        address,
        "POST",
        "/auth/login",
        {
            "username": username,
            "password": base64.b64encode(ciphertext).decode("ascii"),
        },
    )


def test_mock_login_verifies_oaep(mock_server):
    status, payload = request_json(mock_server.address, "GET", "/healthz")
    assert status == 200 and payload["status"] == "ok"

    status, payload = login(mock_server.address, *TEST_ACCOUNT)
    assert status == 200, payload
    assert payload["user_id"] == TEST_ACCOUNT[0]
    for field in ("login_token", "message_token"):
        assert isinstance(payload[field], str) and payload[field]
    assert payload["login_token"] != payload["message_token"]
    assert TEST_ACCOUNT[1] not in json.dumps(payload, ensure_ascii=False)

    # Multi-byte UTF-8 plaintext must survive the OAEP round trip.
    status, payload = login(mock_server.address, *UNICODE_ACCOUNT)
    assert status == 200, payload
    assert payload["user_id"] == UNICODE_ACCOUNT[0]

    status, payload = login(mock_server.address, TEST_ACCOUNT[0], "错误口令")
    assert status == 401 and "detail" in payload

    status, payload = login(mock_server.address, "missing-user", "任意口令")
    assert status == 401 and "detail" in payload


def test_mock_login_accepts_android_probe_corpus(mock_server):
    """The Android OAEP probe corpus must decrypt on the mock side."""
    for username, password in PROBE_CASES:
        status, payload = login(mock_server.address, username, password)
        assert status == 200, f"{username}: {payload}"
        assert payload["user_id"] == username


def test_mock_history_identity_and_pages(mock_server):
    status, _ = request_json(mock_server.address, "GET", "/history/state?character_id=x")
    assert status == 401

    status, login_payload = login(mock_server.address, *TEST_ACCOUNT)
    assert status == 200, login_payload
    token = login_payload["message_token"]

    status, state = request_json(
        mock_server.address,
        "GET",
        f"/history/state?character_id={CHARACTER_ID}",
        token=token,
    )
    assert status == 200, state
    assert state["character_id"] == CHARACTER_ID
    assert state["user_id"] != TEST_ACCOUNT[0]
    uuid.UUID(state["user_id"])
    latest = int(state["latest_index"])
    assert latest >= PAGE_LIMIT + 1

    status, repeated = request_json(
        mock_server.address,
        "GET",
        f"/history/state?character_id={CHARACTER_ID}",
        token=token,
    )
    assert status == 200 and repeated["user_id"] == state["user_id"]

    def page(path: str) -> tuple[int, dict]:
        return request_json(mock_server.address, "GET", path, token=token)

    base = (
        f"/history?protocol_version=2&character_id={CHARACTER_ID}"
        f"&history_epoch={state['history_epoch']}"
    )
    status, first = page(f"{base}&after_index=0&through_index={latest}&limit={PAGE_LIMIT}&direction=desc")
    assert status == 200, first
    assert len(first["items"]) == PAGE_LIMIT
    assert first["has_more"] is True
    boundary = int(first["covered_range"]["after_index"])
    assert boundary >= 0

    status, older = page(f"{base}&after_index=0&through_index={boundary}&limit={PAGE_LIMIT}&direction=desc")
    assert status == 200, older
    assert older["has_more"] is False

    indexes = sorted(int(item["index"]) for item in first["items"] + older["items"])
    assert indexes == list(range(1, latest + 1)), "两页应覆盖连续历史且无重复"

    status, replay = page(f"{base}&after_index=0&through_index={boundary}&limit={PAGE_LIMIT}&direction=desc")
    assert status == 200 and replay["items"] == older["items"]

    status, conflict = page(
        f"/history?protocol_version=2&character_id={CHARACTER_ID}"
        f"&history_epoch=other&after_index=0&limit={PAGE_LIMIT}&direction=desc"
    )
    assert status == 409

    status, invalid = page(f"{base}&after_index=-1&limit={PAGE_LIMIT}&direction=asc")
    assert status == 400


@pytest.fixture(scope="module")
def godot_bin() -> str:
    configured = os.environ.get("GODOT_BIN", "").strip()
    if not configured:
        pytest.skip("未设置 GODOT_BIN，跳过需要 Godot 的真实 WebSocket 回归")
    path = Path(configured)
    if not path.is_file():
        pytest.skip(f"GODOT_BIN 指向的 Godot 不存在：{configured}")
    return str(path)


def run_godot(
    godot: str,
    arguments: list[str],
    timeout: int,
    environment: dict[str, str] | None = None,
) -> subprocess.CompletedProcess[str]:
    try:
        return subprocess.run(
            [godot, "--headless", "--path", str(PROJECT_DIR), *arguments],
            cwd=str(PROJECT_DIR),
            env=environment,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=timeout,
        )
    except subprocess.TimeoutExpired:
        pytest.fail(f"Godot 运行超时（{timeout}s）：{' '.join(arguments)}")


def test_godot_live_websocket_and_reconnect(mock_server, godot_bin):
    imported = run_godot(godot_bin, ["--import"], 300)
    import_output = (imported.stdout or "") + (imported.stderr or "")
    assert imported.returncode == 0, import_output
    lowered = import_output.lower()
    assert "parse error" not in lowered, import_output
    assert "failed to load" not in lowered, import_output

    status, login_payload = login(mock_server.address, *TEST_ACCOUNT)
    assert status == 200, login_payload
    environment = os.environ.copy()
    environment.update(
        {
            "MOCK_CHAT_ADDRESS": mock_server.address,
            "MOCK_CHAT_USERNAME": login_payload["user_id"],
            "MOCK_CHAT_LOGIN_TOKEN": login_payload["login_token"],
            "MOCK_CHAT_MESSAGE_TOKEN": login_payload["message_token"],
            "MOCK_CHAT_CHARACTER": CHARACTER_ID,
        }
    )
    completed = run_godot(
        godot_bin,
        ["--script", RUNNER_SCRIPT],
        timeout=240,
        environment=environment,
    )
    output = (completed.stdout or "") + (completed.stderr or "")
    assert completed.returncode == 0, output
    assert "LIVE_WS PASS" in output, output
    lowered = output.lower()
    assert "script error" not in lowered, output

    mock_log = mock_server.output.text()
    assert "login_ok user=test-user" in mock_log, mock_log
    assert "ws_auth_ok user=test-user capabilities=negative_ack_v1" in mock_log, mock_log
    assert "ws_negative_ack user=test-user" in mock_log, mock_log
    assert "ws_offline_injected user=test-user" in mock_log, mock_log
    assert "ws_auth_rejected code=INVALID_TOKEN" in mock_log, mock_log


def test_godot_live_login_contract(mock_server, godot_bin):
    status, key_payload = request_json(mock_server.address, "GET", "/auth/public_key")
    assert status == 200, key_payload
    public_key = serialization.load_pem_public_key(key_payload["public_key"].encode("ascii"))
    ciphertext = base64.b64encode(
        public_key.encrypt(TEST_ACCOUNT[1].encode("utf-8"), OAEP)
    ).decode("ascii")
    bad_ciphertext = base64.b64encode(public_key.encrypt(b"wrong-password", OAEP)).decode("ascii")

    status, login_payload = login(mock_server.address, *TEST_ACCOUNT)
    assert status == 200, login_payload
    status, state = request_json(
        mock_server.address,
        "GET",
        f"/history/state?character_id={CHARACTER_ID}",
        token=login_payload["message_token"],
    )
    assert status == 200, state

    imported = run_godot(godot_bin, ["--import"], 300)
    import_output = (imported.stdout or "") + (imported.stderr or "")
    assert imported.returncode == 0, import_output

    environment = os.environ.copy()
    environment.update(
        {
            "MOCK_CHAT_ADDRESS": mock_server.address,
            "MOCK_CHAT_USERNAME": login_payload["user_id"],
            "MOCK_CHAT_CIPHERTEXT": ciphertext,
            "MOCK_CHAT_BAD_CIPHERTEXT": bad_ciphertext,
            "MOCK_CHAT_CHARACTER": CHARACTER_ID,
            "MOCK_CHAT_HISTORY_USER_ID": state["user_id"],
        }
    )
    completed = run_godot(
        godot_bin,
        ["--script", LOGIN_RUNNER_SCRIPT],
        timeout=120,
        environment=environment,
    )
    output = (completed.stdout or "") + (completed.stderr or "")
    assert completed.returncode == 0, output
    assert "LIVE_LOGIN PASS" in output, output
    assert "script error" not in output.lower(), output

    mock_log = mock_server.output.text()
    assert "login_ok user=test-user" in mock_log, mock_log
    assert "login_rejected user=test-user reason=wrong_password" in mock_log, mock_log
