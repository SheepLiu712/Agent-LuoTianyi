"""组件全关闭的真实生产生命周期回环验收；只外部模型生成接口离线。"""

from __future__ import annotations

import base64
import json
import os
import sqlite3
import subprocess
import sys
import time
from contextlib import ExitStack, closing
from pathlib import Path
from uuid import uuid4

import pytest
import requests
import websocket
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding
from support.agreement import registration_agreement

from src.infrastructure.data_transfer import decode_import


def _child_environment(server):
    env = dict(os.environ)
    env["PYTHONPATH"] = os.pathsep.join((str(server), str(server / "tests")))
    env["PYTHONIOENCODING"] = "utf-8"
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    for key in tuple(env):
        if key.upper().endswith("_PROXY") or key in {
            "QWEN_API_KEY",
            "SILICONFLOW_API_KEY",
            "OPENAI_API_KEY",
            "AMAP_KEY",
        }:
            env.pop(key, None)
    return env


@pytest.fixture
def component_server(tmp_path, request):
    server = Path(__file__).resolve().parents[3]
    root = tmp_path / "component-instance"
    root.mkdir()
    env = _child_environment(server)
    if getattr(request, "param", True) is False:
        env["OFFLINE_DISABLE_OBSERVABILITY"] = "1"
    if getattr(request, "param", None) == "proactive":
        env["OFFLINE_FAST_PROACTIVE"] = "1"
    http = requests.Session()
    http.trust_env = False
    started = time.monotonic()
    log_path = root / "server.log"
    url = None
    with log_path.open("w", encoding="utf-8") as log:
        process = subprocess.Popen(
            [sys.executable, "-B", "-m", "support.component_startup_offline_server", str(root)],
            cwd=root,
            env=env,
            stdout=log,
            stderr=subprocess.STDOUT,
        )
        try:
            deadline = started + 45
            while time.monotonic() < deadline:
                assert process.poll() is None, log_path.read_text(encoding="utf-8")
                address = root / "address.json"
                if address.exists():
                    url = json.loads(address.read_text(encoding="utf-8"))["url"]
                    try:
                        evidence = http.get(url + "/test/evidence", timeout=0.5)
                        if evidence.ok and evidence.json().get("running"):
                            assert http.get(url + "/auth/public_key", timeout=2).ok
                            break
                    except requests.RequestException:
                        pass
                time.sleep(0.05)
            else:
                pytest.fail("isolated production startup exceeded45s\n" + log_path.read_text(encoding="utf-8"))
            yield url, http, root
        finally:
            if process.poll() is None and url is not None:
                try:
                    http.post(url + "/test/stop", timeout=2)
                except requests.RequestException:
                    pass
            if process.poll() is None:
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=5)
            http.close()
            assert process.returncode == 0, log_path.read_text(encoding="utf-8")
            assert json.loads((root / "closed.json").read_text(encoding="utf-8"))["closed"] is True
            assert time.monotonic() - started < 90


def admin_login(http, url, root):
    password = "isolated-admin-password"
    token = (root / "config/admin_setup_token.txt").read_text(encoding="utf-8").strip()
    response = http.post(
        url + "/admin/api/admin-auth/setup", json={"setup_token": token, "password": password}, timeout=5
    )
    assert response.status_code == 200
    response = http.post(url + "/admin/api/admin-auth/login", json={"password": password}, timeout=5)
    assert response.status_code == 200
    return {"Authorization": "Bearer " + response.json()["token"]}


def test_production_http_archive_merges_native_round_and_restores_to_another_account(component_server):
    url, http, root = component_server
    admin = admin_login(http, url, root)
    token = register_login(http, url, admin, "archive_source")
    other = register_login(http, url, admin, "archive_target")
    ws = connect_chat(url, "archive_source", token)
    try:
        assert send_text(ws, "请只回复：核心链路412")[0] == "核心链路412"
    finally:
        ws.close()
    headers = {"Authorization": f"Bearer {token}"}
    exported = http.get(url + "/user/data/export", headers=headers, timeout=15)
    assert exported.ok, exported.text
    payload, _ = decode_import(exported.content)
    assert payload["version"] == 2
    assert len(payload["chat_rounds"]) == 1
    assert "核心链路412" in {row["content"] for row in payload["memories"]}
    same = restore_archive(http, url, headers, exported.content)
    assert same["imported"]["memories"] == 0
    target = {"Authorization": f"Bearer {other}"}
    restored = restore_archive(http, url, target, exported.content)
    assert restored["imported"]["memories"] == len(payload["memories"])
    reexported = http.get(url + "/user/data/export", headers=target, timeout=15)
    assert reexported.ok, reexported.text
    actual, _ = decode_import(reexported.content)
    assert {row["content"] for row in actual["memories"]} == {row["content"] for row in payload["memories"]}


def restore_archive(http, url, headers, archive):
    view = http.post(url + "/user/data/import/preview", headers=headers, data=archive, timeout=15)
    assert view.ok, view.text
    result = http.post(
        url + "/user/data/import/commit", headers=headers, json={"preview_id": view.json()["preview_id"]}, timeout=15
    )
    assert result.ok and result.json()["success"], result.text
    return result.json()


def encrypted_password(http, url, value):
    public = http.get(url + "/auth/public_key", timeout=5).json()["public_key"]
    key = serialization.load_pem_public_key(public.encode())
    return base64.b64encode(
        key.encrypt(
            value.encode(),
            padding.OAEP(mgf=padding.MGF1(hashes.SHA256()), algorithm=hashes.SHA256(), label=None),
        )
    ).decode()


def register_login(http, url, headers, username):
    code = http.post(url + "/admin/api/invite-codes/generate", headers=headers, json={"count": 1}, timeout=5)
    assert code.status_code == 200
    value = code.json()["codes"][0]
    invite = value if isinstance(value, str) else value["code"]
    password = "isolated-user-password"
    register = http.post(
        url + "/auth/register",
        json={
            **registration_agreement(http, url),
            "username": username,
            "password": encrypted_password(http, url, password),
            "invite_code": invite,
        },
        timeout=5,
    )
    assert register.status_code == 200
    login = http.post(
        url + "/auth/login",
        json={
            "username": username,
            "password": encrypted_password(http, url, password),
        },
        timeout=5,
    )
    assert login.status_code == 200
    return login.json()["message_token"]


def connect_chat(url, username, token):
    ws = websocket.create_connection("ws" + url[4:] + "/chat_ws", timeout=10, http_proxy_host=None)
    assert json.loads(ws.recv())["type"] == "system_ready"
    ws.send(
        json.dumps({"type": "user_auth", "client_msg_id": "auth", "payload": {"username": username, "token": token}})
    )
    assert json.loads(ws.recv())["type"] == "auth_ok"
    while json.loads(ws.recv())["type"] != "chat.ready":
        pass
    return ws


def send_text(ws, text):
    ws.send(json.dumps({"type": "user_text", "client_msg_id": str(uuid4()), "payload": {"message": text}}))
    return receive_reply(ws)


def receive_reply(ws):
    packets = []
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        event = json.loads(ws.recv())
        if event.get("type") == "agent_message":
            packet = event["payload"]
            packets.append(packet)
            if packet["is_final_package"]:
                assert packet["audio_error"] is False
                assert all(p["audio"] == "" for p in packets)
                assert sum(p["is_final_package"] for p in packets) == 1
                return "".join(p["text"] for p in packets), packets[0]["uuid"]
    raise AssertionError("reply did not finish")


def receive_delegation(ws):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        event = json.loads(ws.recv())
        assert event["type"] not in {"error", "agent_message"}, event["type"]
        if event["type"] == "llm_request":
            return event["payload"]
    raise AssertionError("客户端未收到主聊天委托")


@pytest.mark.parametrize(
    "component_server,legacy",
    [(True, False), (True, True), (False, False)],
    indirect=["component_server"],
    ids=["modern", "mixed", "metrics-off"],
)
def test_concurrent_client_reply_routes_and_metrics(component_server, legacy):
    """两名用户同时等待模型结果，逆序回包仍须各自收到本轮回复。"""
    url, http, root = component_server
    headers = admin_login(http, url, root)
    users = ("context_one", "context_two")
    with ExitStack() as stack:
        clients = {}
        for user in users:
            token = register_login(http, url, headers, user)
            clients[user] = connect_chat(url, user, token)
            stack.callback(clients[user].close)
        markers = {user: uuid4().hex for user in users}
        for user, ws in clients.items():
            payload = {"message": markers[user], "llm_mode": {"types": ["main_chat"], "messages": True, "stream": True}}
            if legacy and user == users[0]:
                del payload["llm_mode"]["messages"]
            ws.send(json.dumps({"type": "user_text", "client_msg_id": str(uuid4()), "payload": payload}))
        requests_by_user = {user: receive_delegation(ws) for user, ws in clients.items()}
        first, second = users
        # 乙即使知道甲的委托编号，也不能向甲注入片段。
        forged = {"request_id": requests_by_user[first]["request_id"], "sequence": 0, "delta": "越权片段"}
        clients[second].send(json.dumps({"type": "llm_response", "payload": forged}))
        tokens = {"context_one": 101, "context_two": 202}
        for user in reversed(users):
            request = requests_by_user[user]
            assert request["type"] == "main_chat" and request["stream"]
            if legacy and user == users[0]:
                assert "messages" not in request
                prompt = request["prompt"]
                assert prompt.startswith("reply_qwen_v494q_r1\n\n")
            else:
                assert "prompt" not in request
                assert [m["role"] for m in request["messages"]] == ["system", "system"]
                assert request["messages"][0]["content"] == "reply_qwen_v494q_r1"
                prompt = request["messages"][1]["content"]
            assert [u for u in users if markers[u] in prompt] == [user]
            answer = f"[中性]收到{user}"
            finish_delegation(clients[user], request, answer, tokens[user])
        for user, ws in clients.items():
            assert receive_reply(ws)[0] == f"收到{user}"

        main = stack.enter_context(closing(sqlite3.connect(root / "data/database/isolated.sqlite")))
        metrics = stack.enter_context(closing(sqlite3.connect(root / "runtime/observability.sqlite")))
        expected = {
            main.execute("SELECT uuid FROM users WHERE username=?", (u,)).fetchone()[0]: tokens[u] for u in users
        }
        rows = metrics.execute(
            "SELECT user_id,trace_id,interface_name,success,total_tokens FROM llm_call_metrics "
            "WHERE module_name='skill.reply.generate.luotianyi'"
        ).fetchall()
        if http.get(url + "/test/evidence", timeout=2).json()["metrics_disabled"]:
            assert not rows
            return
        assert len(rows) == 2 and {row[0]: row[4] for row in rows} == expected
        assert len({row[1] for row in rows}) == 2
        for _, trace, interface, success, _ in rows:
            assert trace.startswith("chat:") and interface == "client" and success
            # wait 由异步指标线程提交，客户端收到回复时不保证该记录已经可见。
            deadline = time.monotonic() + 3
            while True:
                phases = [
                    row[0] for row in metrics.execute("SELECT span_name FROM pipeline_spans WHERE trace_id=?", (trace,))
                ]
                if "chat.v2.wait" in phases or time.monotonic() >= deadline:
                    break
                time.sleep(0.02)
            for phase in ("chat.v2.wait", "chat.v2.topic", "chat.v2.retrieval"):
                assert phases.count(phase) == 1, phases

        if not legacy:
            for user, ws in clients.items():
                payload = {"message": "第二条"}
                if user == second:
                    payload["llm_mode"] = {"types": []}
                ws.send(json.dumps({"type": "user_text", "client_msg_id": str(uuid4()), "payload": payload}))
            next_request = receive_delegation(clients[first])
            finish_delegation(clients[first], next_request, "[中性]仍由甲回答", 303)
            assert receive_reply(clients[first])[0] == "仍由甲回答"
            assert receive_reply(clients[second])[0] == "第二条回复"


def finish_delegation(ws, request, answer, tokens):
    final = {"done": True, "content": answer, "usage": {"total_tokens": tokens}}
    for seq, chunk in enumerate(({"delta": answer}, final)):
        payload = {"request_id": request["request_id"], "sequence": seq, **chunk}
        ws.send(json.dumps({"type": "llm_response", "payload": payload}))


@pytest.mark.parametrize("component_server", ["proactive"], indirect=True)
def test_proactive_reply_keeps_owner_but_starts_a_new_request(component_server):
    url, http, root = component_server
    headers = admin_login(http, url, root)
    with ExitStack() as stack:
        clients = {}
        for user in ("observer", "speaker"):
            token = register_login(http, url, headers, user)
            clients[user] = connect_chat(url, user, token)
            stack.callback(clients[user].close)
        ws = clients["speaker"]
        payload = {"message": "一起听歌吧", "llm_mode": {"types": ["main_chat"], "messages": True, "stream": True}}
        ws.send(json.dumps({"type": "user_text", "client_msg_id": str(uuid4()), "payload": payload}))
        ordinary = receive_delegation(ws)
        finish_delegation(ws, ordinary, "[中性]好呀", 101)
        assert receive_reply(ws)[0] == "好呀"
        proactive = receive_delegation(ws)
        assert proactive["request_id"] != ordinary["request_id"]
        finish_delegation(ws, proactive, "[中性]听听这首吧", 202)
        assert receive_reply(ws)[0] == "听听这首吧"
        metrics = stack.enter_context(closing(sqlite3.connect(root / "runtime/observability.sqlite")))
        rows = metrics.execute(
            "SELECT user_id,trace_id,interface_name,total_tokens FROM llm_call_metrics WHERE module_name='skill.reply.generate.luotianyi'"
        ).fetchall()
        main = stack.enter_context(closing(sqlite3.connect(root / "data/database/isolated.sqlite")))
        owner = main.execute("SELECT uuid FROM users WHERE username='speaker'").fetchone()[0]
        assert len(rows) == 2 and rows[0][0] == rows[1][0] == owner
        assert rows[0][1] != rows[1][1] and all(row[1].startswith("chat:") and row[2] == "client" for row in rows)
        assert {row[3] for row in rows} == {101, 202}


def upload_voice(ws, data):
    upload_id = str(uuid4())
    messages = [
        {
            "phase": "begin",
            "upload_id": upload_id,
            "mime_type": "audio/mp4",
            "container": "m4a",
            "codec": "aac_lc",
            "byte_length": len(data),
            "total_chunks": 1,
        },
        {"phase": "chunk", "upload_id": upload_id, "chunk_index": 0, "audio_base64": base64.b64encode(data).decode()},
        {"phase": "finalize", "upload_id": upload_id},
    ]
    result = None
    for payload in messages:
        client_id = str(uuid4())
        ws.send(json.dumps({"type": "user_voice", "client_msg_id": client_id, "payload": payload}))
        while True:
            event = json.loads(ws.recv())
            if event.get("type") == "server_ack" and event.get("reply_to") == client_id:
                ack = event["payload"]
                assert ack["ok"] is True
                result = ack
                break
    # finalize ACK只确认接纳，等实际音频理解/回复终态后才证明对话媒体已持久化。
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        event = json.loads(ws.recv())
        if event.get("type") == "agent_message" and event["payload"]["is_final_package"]:
            assert event["payload"]["audio_error"] is False
            return result
    raise AssertionError("voice upload accepted but dialogue did not finish")


def test_production_component_disabled_register_login_ws_history(component_server):
    url, http, root = component_server
    headers = admin_login(http, url, root)
    token = register_login(http, url, headers, "spec412_user")
    ws = connect_chat(url, "spec412_user", token)
    try:
        replies = [send_text(ws, text)[0] for text in ("请只回复：核心链路412", "请只回复：第二条")]
        assert replies == ["核心链路412", "第二条回复"]
        from support.audio_samples import recorded_aac_bytes

        audio = recorded_aac_bytes()
        uploaded = upload_voice(ws, audio)
        voice_id = uploaded["message_uuid"]
    finally:
        ws.close()
    history = http.get(
        url + "/history",
        params={"username": "spec412_user", "count": 100, "end_index": -1},
        headers={"Authorization": "Bearer " + token},
        timeout=5,
    )
    assert history.status_code == 200
    content = json.dumps(history.json(), ensure_ascii=False)
    for text in replies + ["请只回复：核心链路412", "请只回复：第二条"]:
        assert text in content
    download = url + "/media/audio/" + voice_id
    owner = http.get(download, headers={"Authorization": "Bearer " + token}, timeout=5)
    assert owner.status_code == 200 and owner.content == audio
    assert http.get(download, timeout=5).status_code == 401
    assert http.get(download, headers={"Authorization": "Bearer invalid"}, timeout=5).status_code == 401
    other = register_login(http, url, headers, "spec412_other")
    assert http.get(download, headers={"Authorization": "Bearer " + other}, timeout=5).status_code == 404
    evidence = http.get(url + "/test/evidence", timeout=5).json()
    assert evidence["runtime_type"] == "ServerRuntime"
    assert (
        evidence["world_task_count"]
        == evidence["world_interval_count"]
        == evidence["world_daily_count"]
        == evidence["world_execution_count"]
        == 0
    )
    assert evidence["speaking_enabled"] is False and evidence["legacy_vector_directory_exists"] is False
    assert not any(evidence["resource_attempts"].values())
    assert evidence["chat_memory_embedding_modules"] == evidence["chat_memory_rerank_modules"] == ["chat_memory"]
    assert evidence["published_dynamic_memory_status"] == "written"
    assert evidence["unavailable_reply_memory_status"] == "ignored"
    assert evidence["published_dynamic_count"] == 2
    assert evidence["prompt_count"] > 0
    assert "FindMatchingEvent" in evidence["llm_module_names"]
    assert "skill.singing_selection" in evidence["llm_module_names"]
    assert any("skill.reply.generate" in name for name in evidence["llm_module_names"])
    print(
        "A5_OFFLINE_PRODUCTION_LOOPBACK=PASS; text/terminal/history/world/disabled-resources; "
        "not real provider/benchmark"
    )
