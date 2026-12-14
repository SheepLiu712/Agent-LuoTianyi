#!/usr/bin/env python3
"""Offline Agent-LuoTianyi protocol server for native client development.

The state is deliberately in memory.  It models durable receipts, rotating
credentials, history epochs, the v2 cursor rules, and both websocket wire
protocols so a board can be tested without a production deployment.
"""
from __future__ import annotations
import argparse, asyncio, base64, hashlib, hmac, json, math, struct, time, uuid, wave, zipfile
from pathlib import Path
from datetime import datetime, timezone, timedelta
from io import BytesIO
from typing import Any

from aiohttp import web, WSMsgType
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa


def now_text() -> str:
    return datetime.now(timezone.utc).replace(tzinfo=None).isoformat(sep=" ")


def json_error(detail: Any, status: int = 400, code: str | None = None) -> web.Response:
    body: dict[str, Any] = {"detail": detail}
    if code:
        body["code"] = code
    return web.json_response(body, status=status)


def wav_sine() -> bytes:
    sample_rate, seconds, frequency = 24000, 0.12, 440.0
    samples = [int(9000 * math.sin(2 * math.pi * frequency * i / sample_rate)) for i in range(int(sample_rate * seconds))]
    out = BytesIO()
    with wave.open(out, "wb") as stream:
        stream.setnchannels(1); stream.setsampwidth(2); stream.setframerate(sample_rate)
        stream.writeframes(b"".join(struct.pack("<h", sample) for sample in samples))
    return out.getvalue()


def pcm_sine() -> bytes:
    sample_rate, seconds, frequency = 24000, 0.12, 440.0
    samples = [int(9000 * math.sin(2 * math.pi * frequency * i / sample_rate)) for i in range(int(sample_rate * seconds))]
    return b"".join(struct.pack("<h", sample) for sample in samples)


class MockState:
    def __init__(self) -> None:
        self.private_key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        self.jwt_secret = b"agentluo-phase0-local-secret"
        self.require_agreement = False
        self.agreement_version = "terms-2026-12-v1"
        self.users: dict[str, dict[str, Any]] = {}
        self.history: dict[tuple[str, str], dict[str, Any]] = {}
        self.media: dict[str, dict[str, Any]] = {}
        self.dynamics: list[dict[str, Any]] = []
        self.comments: dict[str, list[dict[str, Any]]] = {}
        self.read_at: dict[str, str] = {}
        self.requests: dict[str, int] = {}
        self.register_decrypt_failures = 0
        self.history_delay = 0.0
        self.chat_clients: set[web.WebSocketResponse] = set()
        self.call_clients: set[web.WebSocketResponse] = set()
        self.calls: dict[str, dict[str, Any]] = {}
        self.voice_uploads: dict[str, dict[str, Any]] = {}
        self.chat_receipts: dict[tuple[str, str], dict[str, Any]] = {}
        self.chat_nacks = 0
        self.chat_nack_retryable = True
        self.chat_drop_acks = 0
        self.chat_duplicate_packets = False
        self.chat_stream_audio = False
        self.chat_auth_errors = 0
        self.chat_pings = 0
        self.chat_typing = 0
        self.voice_completed = 0
        self.call_hold_audio = False
        self.call_drop_ended = False
        self.call_drop_audio_frames = 0
        self.preferences = {}
        self.avatars = {}
        self.avatar_sync_rejections = 0
        self.avatar_sync_rejection_status = 401
        self.avatar_304 = 0
        self.previews = {}
        self.backups = {}
        self.memories = {}
        self.reset_busy = False
        self.commit_fail = False
        self.llm_responses = []
        self.llm_requests = {}
        self.llm_modes = []
        self.llm_cancel_after_delta = False
        self.openai_delay = 0.01
        self.openai_status = 200
        self.openai_active = 0
        self.openai_cancelled = 0
        self.user("dev")["password"] = "password"

    def user(self, username: str) -> dict[str, Any]:
        if username not in self.users:
            self.users[username] = {"uuid": str(uuid.uuid4()), "password": "password", "login_token": None, "accepted": set()}
        return self.users[username]

    def jwt(self, username: str, login_token: str) -> str:
        header = {"alg": "HS256", "typ": "JWT"}
        payload = {"user_uuid": self.user(username)["uuid"], "iat": int(time.time()), "exp": int(time.time()) + 86400,
                   "jti": str(uuid.uuid4()), "session_fp": hmac.new(self.jwt_secret, login_token.encode(), hashlib.sha256).hexdigest()}
        def enc(value: Any) -> str:
            return base64.urlsafe_b64encode(json.dumps(value, separators=(",", ":")).encode()).rstrip(b"=").decode()
        unsigned = enc(header) + "." + enc(payload)
        signature = hmac.new(self.jwt_secret, unsigned.encode(), hashlib.sha256).digest()
        return unsigned + "." + base64.urlsafe_b64encode(signature).rstrip(b"=").decode()

    def issue(self, username: str) -> dict[str, str]:
        user = self.user(username); login = str(uuid.uuid4()); user["login_token"] = login
        token = self.jwt(username, login); user["message_token"] = token
        return {"login_token": login, "message_token": token, "user_id": username}

    def bearer(self, request: web.Request) -> tuple[str, dict[str, Any]] | None:
        value = request.headers.get("Authorization", "")
        if not value.lower().startswith("bearer "):
            return None
        token = value[7:]
        try:
            raw = token.split("."); payload = json.loads(base64.urlsafe_b64decode(raw[1] + "=" * (-len(raw[1]) % 4)))
            expected = hmac.new(self.jwt_secret, (raw[0] + "." + raw[1]).encode(), hashlib.sha256).digest()
            if not hmac.compare_digest(expected, base64.urlsafe_b64decode(raw[2] + "=" * (-len(raw[2]) % 4))) or payload["exp"] <= int(time.time()): return None
            for name, user in self.users.items():
                if user["uuid"] == payload.get("user_uuid") and hmac.compare_digest(payload.get("session_fp", ""), hmac.new(self.jwt_secret, (user["login_token"] or "").encode(), hashlib.sha256).hexdigest()): return name, user
        except (ValueError, KeyError, IndexError, json.JSONDecodeError, TypeError):
            pass
        return None

    def password(self, encoded: str) -> str:
        encrypted = base64.b64decode(encoded)
        return self.private_key.decrypt(encrypted, padding.OAEP(mgf=padding.MGF1(hashes.SHA256()), algorithm=hashes.SHA256(), label=None)).decode()

    def history_state(self, user: dict[str, Any], character: str) -> dict[str, Any]:
        key = (user["uuid"], character)
        if key not in self.history: self.history[key] = {"epoch": str(uuid.uuid4()), "latest": 0, "items": []}
        return self.history[key]

    def commit(self, username: str, character: str, kind: str, content: str, client_id: str) -> dict[str, Any]:
        user = self.user(username); state = self.history_state(user, character); state["latest"] += 1
        item = {"uuid": str(uuid.uuid4()), "index": state["latest"], "timestamp": now_text(), "source": "user", "type": kind,
                "content": content, "client_request_id": client_id, "media": []}
        if kind == "audio": item["content"] = "[语音消息]"; item["media"] = [{"purpose": "user_audio", "available": True, "duration_ms": 120}]
        state["items"].append(item); return item

    def chat_message(self, username: str, character: str, kind: str, payload: dict[str, Any], client_id: str) -> tuple[dict[str, Any], dict[str, Any]]:
        if kind == "text": content = next((payload.get(k) for k in ("message", "text", "content") if isinstance(payload.get(k), str) and payload[k].strip()), "")
        elif kind == "image": content = ""
        else: content = "[语音消息]"
        return self.commit(username, character, kind, content, client_id), {"uuid": str(uuid.uuid4()), "text": content or "收到你的图片啦", "audio": base64.b64encode(wav_sine()).decode(), "expression": "微笑脸"}


STATE = MockState()


async def public_key(request: web.Request) -> web.Response:
    pem = STATE.private_key.public_key().public_bytes(serialization.Encoding.PEM, serialization.PublicFormat.SubjectPublicKeyInfo).decode()
    return web.json_response({"public_key": pem}, headers={"Cache-Control": "no-store"})


async def auth_login(request: web.Request) -> web.Response:
    try:
        body = await request.json(); username = body["username"]; password = STATE.password(body["password"])
    except Exception:
        return json_error("Encryption error", 400)
    user = STATE.user(username)
    if password != user["password"]: return json_error("用户名或密码错误", 401)
    if STATE.require_agreement and STATE.agreement_version not in user["accepted"]: return json_error("请升级到支持用户协议签署的版本，阅读并同意用户协议后再登录。", 403, "AGREEMENT_REQUIRED")
    return web.json_response(STATE.issue(username))


async def auth_register(request: web.Request) -> web.Response:
    if STATE.register_decrypt_failures:
        STATE.register_decrypt_failures -= 1
        STATE.private_key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        return json_error("Encryption error", 400, "PASSWORD_DECRYPT_FAILED")
    try:
        body = await request.json(); username = body["username"]; password = STATE.password(body["password"])
    except Exception: return json_error("Encryption error", 400, "PASSWORD_DECRYPT_FAILED")
    if username in STATE.users: return json_error("注册失败，请检查邀请码或用户名", 400)
    if STATE.require_agreement and not (body.get("accepted") is True and body.get("agreement_version") == STATE.agreement_version): return json_error("请升级到支持用户协议签署的版本，阅读并同意用户协议后再登录。", 403, "AGREEMENT_REQUIRED")
    user = STATE.user(username); user["password"] = password
    user["invite_code"] = body.get("invite_code")
    if body.get("accepted") is True: user["accepted"].add(body.get("agreement_version", STATE.agreement_version))
    return web.json_response({"message": "注册成功", "user_id": username})


async def auth_auto_login(request: web.Request) -> web.Response:
    await asyncio.sleep(0.05)  # Make concurrent refresh requests observable in tests.
    body = await request.json(); username, token = body.get("username", ""), body.get("token", "")
    user = STATE.users.get(username)
    if not user or not hmac.compare_digest(user.get("login_token") or "", token): return json_error("登录失败，自动登录验证未通过", 401)
    if STATE.require_agreement and STATE.agreement_version not in user["accepted"]: return json_error("请升级到支持用户协议签署的版本，阅读并同意用户协议后再登录。", 403, "AGREEMENT_REQUIRED")
    result = STATE.issue(username); result["message"] = "登录成功"; return web.json_response(result)


async def auth_reset(request: web.Request) -> web.Response:
    try: body = await request.json(); password = STATE.password(body["new_password"])
    except Exception: return json_error("Encryption error", 400)
    old = next((name for name, user in STATE.users.items() if user.get("invite_code") == body.get("invite_code")), None)
    if old is None: return json_error("邀请码无效", 400)
    user = STATE.users.pop(old); name = body.get("new_username", old); user["password"] = password; user["login_token"] = None; user["message_token"] = None; STATE.users[name] = user
    return web.json_response({"message": "重置成功", "username": name})


async def agreement_policy(request: web.Request) -> web.Response: return web.json_response({"require_acceptance": STATE.require_agreement}, headers={"Cache-Control": "no-store"})
async def agreement(request: web.Request) -> web.Response:
    return web.json_response({"version": STATE.agreement_version, "title": "AgentLuo Phase 0 agreement", "format": "agreement.richtext.v1", "blocks": [{"font_size": 16, "align": "justify", "runs": [{"text": "Local development agreement", "bold": False}]}]}, headers={"Cache-Control": "no-store"})
async def agreement_accept(request: web.Request) -> web.Response:
    body = await request.json(); credential = body.get("credential", {}); username = credential.get("username", "")
    try:
        if credential.get("kind") not in ("password", "auto_login"): raise ValueError()
        password = STATE.password(credential["password"]) if credential.get("kind") == "password" else None
        user = STATE.users.get(username)
        if credential.get("kind") == "auto_login" and (not user or user.get("login_token") != credential.get("token")): raise ValueError()
        if password is not None and (not user or password != user["password"]): raise ValueError()
    except Exception: return json_error("身份验证失败", 401)
    if body.get("accepted") is not True: return json_error("必须明确提交同意", 422, "INVALID_AGREEMENT_INPUT")
    if body.get("agreement_version") != STATE.agreement_version: return json_error("用户协议已更新，请重新阅读", 409, "AGREEMENT_CHANGED")
    user["accepted"].add(STATE.agreement_version); return web.json_response({"agreement_version": STATE.agreement_version, "accepted_at": datetime.now(timezone(timedelta(hours=8))).replace(microsecond=0).isoformat()})


def auth_user(request: web.Request) -> tuple[str, dict[str, Any]] | web.Response:
    identity = STATE.bearer(request)
    return identity if identity else json_error("消息令牌无效或已过期", 401)


async def history_state(request: web.Request) -> web.Response:
    identity = auth_user(request)
    if isinstance(identity, web.Response): return identity
    character = request.query.get("character_id", "");
    if not character.strip() or len(character) > 64: return json_error("角色标识无效", 422)
    state = STATE.history_state(identity[1], character); return web.json_response({"history_epoch": state["epoch"], "latest_index": state["latest"], "user_id": identity[1]["uuid"], "character_id": character})


async def history(request: web.Request) -> web.Response:
    if STATE.history_delay: await asyncio.sleep(STATE.history_delay)
    identity = auth_user(request)
    if isinstance(identity, web.Response): return identity
    q = request.query
    if q.get("protocol_version") != "2": return json_error("历史查询协议版本错误", 422)
    character, epoch = q.get("character_id", ""), q.get("history_epoch", ""); state = STATE.history_state(identity[1], character)
    if epoch != state["epoch"]: return web.json_response({"detail": {"code": "HISTORY_EPOCH_MISMATCH"}}, status=409)
    try: after, through, limit = int(q.get("after_index", "0")), int(q["through_index"]), min(200, max(1, int(q.get("limit", "50"))))
    except (KeyError, ValueError): return json_error("新版历史必须指定角色、历史版本和查询上界", 422)
    if not (0 <= after <= through <= state["latest"]): return json_error("分页范围越界", 422)
    desc = q.get("direction", "desc") == "desc"; rows = [x for x in state["items"] if after < x["index"] <= through]; rows.sort(key=lambda x: x["index"], reverse=desc)
    has_more = len(rows) > limit; selected = rows[:limit]; selected.sort(key=lambda x: x["index"])
    if not has_more: covered = {"after_index": after, "through_index": through}; boundary = None
    elif desc: boundary = rows[limit - 1]["index"] - 1; covered = {"after_index": boundary, "through_index": through}
    else: boundary = rows[limit - 1]["index"]; covered = {"after_index": after, "through_index": boundary}
    return web.json_response({"protocol_version": 2, "history_epoch": epoch, "snapshot_latest_index": state["latest"], "items": selected, "covered_range": covered, "has_more": has_more, "next_boundary": boundary})


async def media_status(request: web.Request) -> web.Response:
    identity = auth_user(request)
    if isinstance(identity, web.Response): return identity
    body = await request.json(); state = STATE.history_state(identity[1], body.get("character_id", ""))
    if body.get("history_epoch") != state["epoch"]: return web.json_response({"detail": {"code": "HISTORY_EPOCH_MISMATCH"}}, status=409)
    result = []
    for entry in body.get("items", []):
        item = {"message_uuid": entry["message_uuid"], "purpose": entry["purpose"], "available": entry["message_uuid"] in STATE.media}
        if entry["purpose"] == "user_audio": item["duration_ms"] = 120
        if item["available"]:
            medium = STATE.media[entry["message_uuid"]]
            item.update({"mime_type": medium["mime"], "byte_length": len(medium["data"])})
        result.append(item)
    return web.json_response({"history_epoch": state["epoch"], "items": result})


async def media_download(request: web.Request) -> web.Response:
    identity = auth_user(request)
    if isinstance(identity, web.Response): return identity
    state = STATE.history_state(identity[1], request.query.get("character_id", ""))
    if request.query.get("history_epoch") != state["epoch"]: return web.json_response({"detail": {"code": "HISTORY_EPOCH_MISMATCH"}}, status=409)
    data = STATE.media.get(request.match_info["uuid"])
    if not data or request.match_info["purpose"] == "assistant_tts": return json_error("媒体不存在或无权访问", 404)
    return web.Response(body=data["data"], content_type=data["mime"], headers={"Cache-Control": "private, no-store"})


def post_view(item: dict[str, Any], username: str) -> dict[str, Any]:
    item = dict(item); item.update({"author_type": "user", "author_name": username, "visibility": item.get("visibility", "private"), "status": "published", "comment_count": len(STATE.comments.get(item["id"], []))})
    return item


def paginate(items: list[dict[str, Any]], request: web.Request) -> dict[str, Any]:
    limit = min(100, max(1, int(request.query.get("limit", "20"))))
    cursor = request.query.get("cursor", "")
    start = next((i + 1 for i, item in enumerate(items) if item.get("cursor", item["id"]) == cursor), len(items)) if cursor else 0
    selected = items[start:start + limit]; more = start + limit < len(items)
    return {"items": selected, "has_more": more, "next_cursor": selected[-1].get("cursor", selected[-1]["id"]) if selected and more else None}


def body_message_user(body: dict[str, Any]) -> dict[str, Any] | None:
    user = STATE.users.get(body.get("username"))
    token = body.get("token")
    if not user or not isinstance(token, str) or not user.get("message_token") or not hmac.compare_digest(user["message_token"], token): return None
    return user


async def dynamics(request: web.Request) -> web.Response:
    identity = auth_user(request)
    if isinstance(identity, web.Response): return identity
    username, user = identity; visible = [post_view(x, username) for x in reversed(STATE.dynamics) if x["owner_user_id"] == user["uuid"] or x.get("visibility") == "global"]
    return web.json_response(paginate(visible, request))
async def dynamics_post(request: web.Request) -> web.Response:
    body = await request.json(); user = body_message_user(body)
    if not user: return json_error("消息令牌无效或已过期", 401)
    content = str(body.get("content", ""));
    if not content.strip(): return json_error("动态内容不能为空", 400)
    item = {"id": str(uuid.uuid4()), "owner_user_id": user["uuid"], "content": content, "created_at": now_text(), "updated_at": now_text(), "cursor": now_text() + "|" + str(uuid.uuid4()), "image_refs": [], "allow_comment": True}
    STATE.dynamics.append(item); return web.json_response({"item": post_view(item, body["username"])})
async def dynamics_unread(request: web.Request) -> web.Response:
    identity = auth_user(request)
    if isinstance(identity, web.Response): return identity
    username, user = identity; last = STATE.read_at.get(username, "")
    dynamic_count = sum(1 for item in STATE.dynamics if item["owner_user_id"] == user["uuid"] and item["created_at"] > last)
    comment_count = sum(1 for rows in STATE.comments.values() for item in rows if item["owner_user_id"] == user["uuid"] and item["created_at"] > last)
    count = dynamic_count + comment_count
    return web.json_response({"has_unread": count > 0, "unread_count": count, "unread_dynamic_count": dynamic_count, "unread_comment_count": comment_count, "last_read_dynamic_at": last or None, "last_read_comment_at": None})
async def dynamics_read(request: web.Request) -> web.Response:
    body = await request.json(); user = body_message_user(body)
    if not user: return json_error("消息令牌无效或已过期", 401)
    STATE.read_at[body["username"]] = now_text(); return web.json_response({"ok": True, "last_read_dynamic_at": STATE.read_at[body["username"]], "last_read_comment_at": STATE.read_at[body["username"]]})
async def comments(request: web.Request) -> web.Response:
    identity = auth_user(request)
    if isinstance(identity, web.Response): return identity
    return web.json_response(paginate(list(reversed(STATE.comments.get(request.match_info["id"], []))), request))
async def comment_post(request: web.Request) -> web.Response:
    body = await request.json(); user = body_message_user(body)
    if not user: return json_error("消息令牌无效或已过期", 401)
    content = str(body.get("content", ""));
    if not content.strip(): return json_error("评论内容不能为空", 400)
    item = {"id": str(uuid.uuid4()), "dynamic_id": request.match_info["id"], "parent_comment_id": body.get("parent_comment_id"), "owner_user_id": user["uuid"], "content": content, "status": "published", "created_at": now_text(), "updated_at": now_text()}; STATE.comments.setdefault(item["dynamic_id"], []).append(item)
    return web.json_response({"item": item})
async def capability(request: web.Request) -> web.Response:
    identity = auth_user(request)
    if isinstance(identity, web.Response): return identity
    return web.json_response({"available": True, "character_id": request.query.get("character_id", "luotianyi"), "reason": "available"})


async def preference(request: web.Request) -> web.Response:
    body = await request.json()
    if not body_message_user(body): return json_error("invalid message token", 401)
    username = body["username"]
    if request.path.endswith("overwrite"):
        prefs = body.get("preferences")
        if not isinstance(prefs, dict) or ("relationship" in prefs and not isinstance(prefs["relationship"], str)):
            return json_error("relationship must be a string; preferences must be an object", 422)
        STATE.preferences[username] = prefs
        return web.json_response({"status": "success", "message": "Preferences overwritten successfully"})
    return web.json_response({"preferences": STATE.preferences.get(username, {})})


def avatar_state(username: str) -> dict:
    return STATE.avatars.setdefault(username, {"revision": "1", "user": None, "agent": None, "sync_token": "sync-" + uuid.uuid4().hex})


async def avatars(request: web.Request) -> web.Response:
    username = request.query.get("username", "")
    state = avatar_state(username)
    sync = request.headers.get("Authorization") == "Bearer " + state["sync_token"]
    if sync and STATE.avatar_sync_rejections:
        STATE.avatar_sync_rejections -= 1
        return json_error("sync token expired", STATE.avatar_sync_rejection_status)
    identity = STATE.bearer(request)
    if not sync and (not identity or identity[0] != username): return json_error("invalid avatar credentials", 401)
    if not sync: state["sync_token"] = "sync-" + uuid.uuid4().hex
    etag = '"' + state["revision"] + '"'
    headers = {"ETag": etag, "X-Avatar-Token": state["sync_token"], "Cache-Control": "no-store"}
    if request.headers.get("If-None-Match") == etag:
        STATE.avatar_304 += 1
        return web.Response(status=304, headers=headers)
    return web.json_response(state, headers=headers)


async def avatar_upload(request: web.Request) -> web.Response:
    identity = auth_user(request)
    if isinstance(identity, web.Response): return identity
    if identity[0] != request.query.get("username"): return json_error("wrong account", 403)
    side = request.match_info["side"]
    if side not in ("user", "agent"): return json_error("invalid side", 422)
    body = await request.json()
    if "image" not in body: return json_error("image is required", 422)
    data = body["image"]
    if data is not None and (not isinstance(data, str) or len(data) > 2796236): return json_error("avatar too large", 422)
    state = avatar_state(identity[0]); state[side] = data; state["revision"] = str(int(state["revision"]) + 1)
    return web.json_response(state, headers={"ETag": '"' + state["revision"] + '"'})


def export_bytes(username: str, scope: str, fmt: str) -> bytes:
    user = STATE.user(username)
    rows = [item for (owner, _), state in STATE.history.items() if owner == user["uuid"] for item in state["items"]]
    memories = STATE.memories.get(username, [])
    if fmt != "zip":
        lines = ([row["content"] for row in rows] if scope != "memory" else []) + (memories if scope != "chat" else [])
        return ("\n".join(lines) + "\n").encode()
    out = BytesIO()
    data = {"format": "agentluo-data", "version": 1, "scope": scope, "source_user_id": user["uuid"], "exported_at": now_text(), "conversations": rows if scope != "memory" else [], "memories": memories if scope != "chat" else [], "contexts": [], "profile": {}, "media": [], "warnings": []}
    encoded = json.dumps(data, ensure_ascii=False).encode()
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as archive:
        archive.writestr("data.json", encoded)
        archive.writestr("manifest.json", json.dumps({"format": "agentluo-data", "version": 1, "scope": scope, "warnings": [], "files": {"data.json": hashlib.sha256(encoded).hexdigest()}}))
    return out.getvalue()


async def data_export(request: web.Request) -> web.Response:
    identity = auth_user(request)
    if isinstance(identity, web.Response): return identity
    scope, fmt = request.query.get("scope", "all"), request.query.get("format", "zip")
    if scope not in ("all", "chat", "memory") or fmt not in ("zip", "markdown", "txt"): return json_error("invalid export format/scope", 422)
    return web.Response(body=export_bytes(identity[0], scope, fmt), content_type="application/zip" if fmt == "zip" else "text/plain")


async def import_preview(request: web.Request) -> web.Response:
    identity = auth_user(request)
    if isinstance(identity, web.Response): return identity
    fmt, scope = request.query.get("source_format", ""), request.query.get("scope", "all")
    if fmt not in ("auto", "native", "chatgpt", "sillytavern", "generic") or scope not in ("all", "chat", "memory"): return json_error({"code": "Unknown source format"}, 400)
    if request.content_type != "application/octet-stream": return json_error("binary payload required", 415)
    payload = await request.read()
    try:
        if zipfile.is_zipfile(BytesIO(payload)):
            if fmt not in ("auto", "native"): raise ValueError("wrong source format")
            with zipfile.ZipFile(BytesIO(payload)) as archive:
                if sum(item.file_size for item in archive.infolist()) > 32 * 1024 * 1024: raise ValueError("archive too large")
                data = json.loads(archive.read("data.json")); chat, memory = data["conversations"], data["memories"]
                fmt = "native"
        else:
            try: data = json.loads(payload)
            except ValueError: data = [json.loads(line) for line in payload.decode().splitlines() if line.strip()]
            rows = data if isinstance(data, list) else data.get("messages", [])
            if fmt == "auto": fmt = "chatgpt" if isinstance(data, dict) and "mapping" in data else "generic"
            if fmt == "chatgpt":
                docs = data if isinstance(data, list) else [data]
                rows = [{"content": "\n".join(node["message"].get("content", {}).get("parts", []))} for doc in docs for node in doc.get("mapping", {}).values() if node.get("message")]
            if fmt == "sillytavern": rows = [{"content": row.get("mes", "")} for row in rows if "mes" in row]
            chat, memory = ([{"content": row["content"]} for row in rows if isinstance(row, dict) and isinstance(row.get("content"), str)], [])
        if scope == "chat": memory = []
        if scope == "memory": chat = []
        if not chat and not memory: raise ValueError("empty import")
    except (ValueError, KeyError, TypeError, AttributeError, zipfile.BadZipFile, UnicodeError): return json_error({"code": "invalid import payload"}, 400)
    preview_id = str(uuid.uuid4())
    STATE.previews[preview_id] = {"username": identity[0], "chat": chat, "memory": memory, "scope": scope, "character": request.query.get("character_id", "luotianyi"), "committed": False}
    return web.json_response({"preview_id": preview_id, "source_format": fmt, "scope": scope, "counts": {"conversations": len(chat), "memories": len(memory), "media": 0}, "warnings": []})


async def import_commit(request: web.Request) -> web.Response:
    identity = auth_user(request)
    if isinstance(identity, web.Response): return identity
    body = await request.json(); preview = STATE.previews.get(body.get("preview_id"))
    if not preview or preview["username"] != identity[0]: return json_error("preview not found", 404)
    if "result" in preview: return web.json_response(preview["result"])
    mode = body.get("mode")
    if mode not in ("merge", "replace") or (mode == "replace" and body.get("confirm_replace") is not True): return json_error("replace requires confirmation", 422)
    backup_id = str(uuid.uuid4()) if mode == "replace" else None
    if backup_id: STATE.backups[backup_id] = (identity[0], export_bytes(identity[0], "all", "zip"))
    if STATE.commit_fail:
        return web.json_response({"success": False, "committed": False, "failed_phase": "commit", "backup_id": backup_id, "error": "MockCommitFailure"})
    state = STATE.history_state(identity[1], preview["character"])
    if mode == "replace":
        if preview["scope"] != "memory": state.update(epoch=str(uuid.uuid4()), latest=0, items=[])
        if preview["scope"] != "chat": STATE.memories[identity[0]] = []
    for row in preview["chat"]: STATE.commit(identity[0], preview["character"], "text", str(row.get("content", "")), uuid.uuid4().hex)
    STATE.memories.setdefault(identity[0], []).extend(preview["memory"])
    if body.get("extract_memories"): STATE.memories[identity[0]].extend(str(row.get("content", "")) for row in preview["chat"])
    preview["committed"] = True
    preview["result"] = {"success": True, "committed": True, "failed_phase": None, "backup_id": backup_id, "imported": {"conversations": len(preview["chat"]), "memories": len(preview["memory"])}, "skipped": {"conversations": 0, "memories": 0}, "extraction": {"status": "succeeded" if body.get("extract_memories") else "not_requested", "memories": len(preview["chat"]) if body.get("extract_memories") else 0}, "warnings": []}
    return web.json_response(preview["result"])


async def backup_download(request: web.Request) -> web.Response:
    identity = auth_user(request)
    if isinstance(identity, web.Response): return identity
    backup = STATE.backups.get(request.match_info["backup_id"])
    if not backup or backup[0] != identity[0]: return json_error("backup not found", 404)
    return web.Response(body=backup[1], content_type="application/zip")


async def data_reset(request: web.Request) -> web.Response:
    identity = auth_user(request)
    if isinstance(identity, web.Response): return identity
    body = await request.json()
    if body.get("username") != identity[0]: return json_error("wrong account", 403)
    if STATE.reset_busy: return json_error({"code": "USER_INTERACTION_BUSY", "retryable": True}, 409)
    for (owner, _), state in STATE.history.items():
        if owner == identity[1]["uuid"]: state.update(epoch=str(uuid.uuid4()), latest=0, items=[])
    STATE.memories.pop(identity[0], None)
    STATE.preferences.pop(identity[0], None)
    return web.json_response({"ok": True})


async def client_model_types(request: web.Request) -> web.Response:
    identity = auth_user(request)
    if isinstance(identity, web.Response): return identity
    return web.json_response({"types": [{"id": "chat", "name": "Chat", "model_kind": "llm", "requires_json": False, "requires_thinking": False}, {"id": "vision", "name": "Vision", "model_kind": "vlm", "requires_json": False, "requires_thinking": False}]})


async def mock_openai(request: web.Request) -> web.StreamResponse:
    if request.headers.get("Authorization") != "Bearer mock-key": return json_error("invalid provider key", 401)
    if STATE.openai_status != 200: return json_error("mock provider error", STATE.openai_status)
    body = await request.json()
    if not body.get("model") or not isinstance(body.get("messages"), list): return json_error("invalid OpenAI body", 422)
    if not body.get("stream"): return web.json_response({"choices": [{"message": {"role": "assistant", "content": "offline mock reply"}, "finish_reason": "stop"}], "usage": {"completion_tokens": 3}})
    response = web.StreamResponse(headers={"Content-Type": "text/event-stream"}); await response.prepare(request)
    STATE.openai_active += 1
    try:
        await response.write(b": mock comment\r\n\r\n")
        for piece in ("offline ", "mock ", "reply"):
            await asyncio.sleep(STATE.openai_delay)
            ending = "\r\r" if piece == "offline " else "\r\n\r\n"
            data = ("data: " + json.dumps({"choices": [{"delta": {"content": piece}, "finish_reason": None}]}) + ending).encode()
            # Exercise bare CR, CRLF and record fragmentation across HTTP writes.
            await response.write(data[:9]); await response.write(data[9:])
        await response.write(b'data: {"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"completion_tokens":3}}\n\ndata: [DONE]\n\n')
        await response.write_eof()
    except (ConnectionResetError, BrokenPipeError): STATE.openai_cancelled += 1
    except asyncio.CancelledError:
        STATE.openai_cancelled += 1
        raise
    finally: STATE.openai_active -= 1
    return response


async def chat_ws(request: web.Request) -> web.WebSocketResponse:
    ws = web.WebSocketResponse(max_msg_size=16 * 1024 * 1024); await ws.prepare(request); STATE.chat_clients.add(ws)
    await ws.send_json({"type": "system_ready", "ts": int(time.time() * 1000), "payload": {"message": "WebSocket connected. Please send auth first.", "require_auth_before_chat": True}})
    username = None; character = "luotianyi"; ping = -1; client_mode = {}
    try:
        async for message in ws:
            if message.type != WSMsgType.TEXT: continue
            try: obj = json.loads(message.data); typ, payload = obj.get("type"), obj.get("payload", {})
            except json.JSONDecodeError: await ws.send_json({"type": "error", "payload": {"code": "BAD_JSON", "message": "invalid JSON"}}); continue
            if username is None:
                if typ != "user_auth": await ws.send_json({"type": "auth_error", "payload": {"code": "MISSING_AUTH_FIELDS"}}); continue
                if STATE.chat_auth_errors:
                    STATE.chat_auth_errors -= 1
                    await ws.send_json({"type": "auth_error", "payload": {"code": "INVALID_TOKEN"}}); continue
                token = payload.get("token", ""); identity = next(((name, u) for name, u in STATE.users.items() if u.get("message_token") and hmac.compare_digest(u["message_token"], token)), None)
                if not identity: await ws.send_json({"type": "auth_error", "payload": {"code": "INVALID_TOKEN"}}); continue
                username = identity[0]; await ws.send_json({"type": "auth_ok", "ts": int(time.time() * 1000), "reply_to": obj.get("client_msg_id"), "payload": {"message": f"authentication successful for user {username}", "capabilities": payload.get("capabilities", [])}}); await ws.send_json({"type": "chat.ready", "ts": int(time.time() * 1000), "payload": {"character_id": character, "interaction_id": str(uuid.uuid4()), "schema_version": 1}}); continue
            if typ == "llm_response":
                pending = STATE.llm_requests.get(payload.get("request_id"))
                if not pending or pending["ws"] is not ws or pending["done"]: continue
                STATE.llm_responses.append(payload)
                STATE.llm_responses[:] = STATE.llm_responses[-1024:]
                if payload.get("error"):
                    pending["done"] = True; pending["error"] = payload["error"]; continue
                if type(payload.get("sequence")) is not int or payload["sequence"] != pending["sequence"]:
                    pending["done"] = True; pending["error"] = "INVALID_SEQUENCE"; continue
                pending["sequence"] += 1
                if payload.get("done") is True:
                    pending["done"] = True
                    if payload.get("content") != "".join(pending["parts"]): pending["error"] = "CONTENT_MISMATCH"; continue
                    content = payload["content"]; message_id = uuid.uuid4().hex
                    await ws.send_json({"type": "agent_message", "payload": {"uuid": message_id, "text": content, "packet_sequence": 0, "is_final_package": True}})
                    state = STATE.history_state(STATE.user(username), character); state["latest"] += 1
                    assistant = {"uuid": message_id, "index": state["latest"], "timestamp": now_text(), "source": "assistant", "type": "text", "content": content, "media": []}
                    state["items"].append(assistant)
                    await ws.send_json({"type": "message.committed", "payload": {"character_id": character, "history_epoch": state["epoch"], "latest_index": state["latest"], "item": assistant}})
                else:
                    delta = payload.get("delta")
                    if not isinstance(delta, str) or not delta: pending["done"] = True; pending["error"] = "INVALID_DELTA"; continue
                    pending["parts"].append(delta)
                    if STATE.llm_cancel_after_delta and not pending["cancelled"]:
                        pending["cancelled"] = True
                        await ws.send_json({"type": "llm_cancel", "payload": {"request_id": payload["request_id"]}})
            elif typ == "hb_ping":
                STATE.chat_pings += 1
                value = payload.get("ping_id");
                if isinstance(value, int) and value > ping: ping = value; await ws.send_json({"type": "hb_pong", "payload": {"ping_id": value, "server_ts": int(time.time() * 1000)}})
            elif typ == "call.switch_prepare": await ws.send_json({"protocol": "call.v1", "type": "call.switch_ready", "client_request_id": obj.get("client_request_id", str(uuid.uuid4())), "character_id": character})
            elif typ in ("user_text", "user_image"):
                key = (username, obj.get("client_msg_id", ""))
                if key in STATE.chat_receipts:
                    await ws.send_json(STATE.chat_receipts[key]); continue
                if STATE.chat_nacks:
                    STATE.chat_nacks -= 1
                    await ws.send_json({"type": "server_ack", "reply_to": obj.get("client_msg_id"), "payload": {"ok": False, "retryable": STATE.chat_nack_retryable, "code": "MOCK_NACK"}}); continue
                kind = "text" if typ == "user_text" else "image"; receipt, answer = STATE.chat_message(username, character, kind, payload, obj.get("client_msg_id", str(uuid.uuid4())))
                ack = {"type": "server_ack", "reply_to": obj.get("client_msg_id"), "payload": {"ok": True, "received_event_type": typ, "message_uuid": receipt["uuid"], "index": receipt["index"], "history_epoch": STATE.history_state(STATE.user(username), character)["epoch"], "client_request_id": obj.get("client_msg_id")}}
                STATE.chat_receipts[key] = ack
                if STATE.chat_drop_acks: STATE.chat_drop_acks -= 1
                else: await ws.send_json(ack)
                await ws.send_json({"type": "message.committed", "payload": {"character_id": character, "history_epoch": STATE.history_state(STATE.user(username), character)["epoch"], "latest_index": receipt["index"], "item": receipt}})
                if isinstance(payload.get("llm_mode"), dict): client_mode = payload["llm_mode"]
                STATE.llm_modes.append(client_mode); STATE.llm_modes[:] = STATE.llm_modes[-128:]
                if client_mode.get("types"):
                    request_id = "llm-" + uuid.uuid4().hex
                    STATE.llm_requests[request_id] = {"ws": ws, "sequence": 0, "parts": [], "done": False, "cancelled": False, "error": None}
                    llm_payload = {"request_id": request_id, "type": client_mode["types"][0], "module": "chat", "prompt": payload.get("text", "Describe this image"), "params": {}, "stream": True, "model_kind": "vlm" if typ == "user_image" else "llm", "use_json": False, "enable_thinking": False}
                    if typ == "user_image": llm_payload["image_base64"] = payload.get("image_base64", "")
                    await ws.send_json({"type": "llm_request", "payload": llm_payload})
                    continue
                packet = {"type": "agent_message", "ts": int(time.time() * 1000), "payload": {**answer, "is_final_package": False, "audio_error": None, "error_code": None, "display_in_chat": True, "is_ephemeral": False, "packet_sequence": 0}}
                tail_audio = b""
                if STATE.chat_stream_audio:
                    wav = bytearray(base64.b64decode(answer["audio"]))
                    struct.pack_into("<I", wav, 4, 0xFFFFFFFF); struct.pack_into("<I", wav, 40, 0xFFFFFFFF)
                    split = 44 + 2400
                    packet["payload"]["audio"] = base64.b64encode(wav[:split]).decode(); tail_audio = bytes(wav[split:])
                await ws.send_json(packet)
                if STATE.chat_duplicate_packets: await ws.send_json(packet)
                final_sequence = 1
                if tail_audio:
                    await ws.send_json({"type": "agent_message", "payload": {"uuid": answer["uuid"], "audio": base64.b64encode(tail_audio).decode(), "packet_sequence": 1, "is_final_package": False}})
                    final_sequence = 2
                await ws.send_json({"type": "agent_message", "ts": int(time.time() * 1000), "payload": {"uuid": answer["uuid"], "text": "", "audio": "", "expression": "", "is_final_package": True, "audio_error": False, "error_code": None, "display_in_chat": True, "is_ephemeral": False, "packet_sequence": final_sequence}})
                state = STATE.history_state(STATE.user(username), character); state["latest"] += 1
                assistant = {"uuid": answer["uuid"], "index": state["latest"], "timestamp": now_text(), "source": "assistant", "type": "text", "content": answer["text"], "media": []}
                state["items"].append(assistant)
                await ws.send_json({"type": "message.committed", "payload": {"character_id": character, "history_epoch": state["epoch"], "latest_index": state["latest"], "item": assistant}})
            elif typ == "user_touch": await ws.send_json({"type": "server_ack", "reply_to": obj.get("client_msg_id"), "payload": {"ok": True, "received_event_type": typ}})
            elif typ == "user_typing": STATE.chat_typing += 1
            elif typ == "user_voice": await handle_voice(ws, obj, username, character)
    finally: STATE.chat_clients.discard(ws)
    return ws


async def handle_voice(ws: web.WebSocketResponse, obj: dict[str, Any], username: str, character: str) -> None:
    payload, phase, upload_id = obj.get("payload", {}), obj.get("payload", {}).get("phase"), obj.get("payload", {}).get("upload_id")
    key = (username, obj.get("client_msg_id", ""))
    if key in STATE.chat_receipts:
        await ws.send_json(STATE.chat_receipts[key]); return
    if phase == "begin":
        if not upload_id or payload.get("mime_type") != "audio/mp4" or payload.get("container") != "m4a" or payload.get("codec") != "aac_lc" or not 1 <= int(payload.get("byte_length", 0)) <= 1048576 or not 1 <= int(payload.get("total_chunks", 0)) <= 32:
            await ws.send_json({"type": "server_ack", "reply_to": obj.get("client_msg_id"), "payload": {"ok": False, "received_event_type": "user_voice", "code": "BAD_MESSAGE", "retryable": False}}); return
        STATE.voice_uploads[upload_id] = {"username": username, "chunks": {}, "total": payload["total_chunks"], "byte_length": payload["byte_length"], "duration_ms": payload.get("duration_ms", 0)}
    elif phase == "chunk" and upload_id in STATE.voice_uploads:
        try:
            chunk = base64.b64decode(payload.get("audio_base64", ""), validate=True); index = int(payload["chunk_index"])
            if not 0 <= index < STATE.voice_uploads[upload_id]["total"] or len(chunk) > 48 * 1024: raise ValueError
            prior = STATE.voice_uploads[upload_id]["chunks"].get(index)
            if prior is not None and prior != payload["audio_base64"]:
                await ws.send_json({"type": "server_ack", "reply_to": obj.get("client_msg_id"), "payload": {"ok": False, "received_event_type": "user_voice", "code": "VOICE_UPLOAD_CONFLICT", "retryable": False}}); return
            STATE.voice_uploads[upload_id]["chunks"][index] = payload["audio_base64"]
        except (ValueError, TypeError, KeyError):
            await ws.send_json({"type": "server_ack", "reply_to": obj.get("client_msg_id"), "payload": {"ok": False, "received_event_type": "user_voice", "code": "BAD_MESSAGE", "retryable": False}}); return
    elif phase == "abort": STATE.voice_uploads.pop(upload_id, None)
    elif phase == "finalize":
        upload = STATE.voice_uploads.get(upload_id)
        if not upload or len(upload["chunks"]) != upload["total"]:
            await ws.send_json({"type": "server_ack", "reply_to": obj.get("client_msg_id"), "payload": {"ok": False, "received_event_type": "user_voice", "code": "VOICE_MISSING_CHUNKS", "retryable": True}}); return
        data = b"".join(base64.b64decode(upload["chunks"][i]) for i in range(upload["total"]))
        if len(data) != upload["byte_length"] or b"ftyp" not in data[:64] or b"moov" not in data or not 500 <= upload["duration_ms"] <= 30500:
            await ws.send_json({"type": "server_ack", "reply_to": obj.get("client_msg_id"), "payload": {"ok": False, "code": "INVALID_M4A", "retryable": False}}); return
        receipt = STATE.commit(username, character, "audio", "[语音消息]", upload_id); STATE.voice_uploads.pop(upload_id, None)
        STATE.media[receipt["uuid"]] = {"data": data, "mime": "audio/mp4"}; STATE.voice_completed += 1
        epoch = STATE.history_state(STATE.user(username), character)["epoch"]
        ack = {"type": "server_ack", "reply_to": obj.get("client_msg_id"), "payload": {"ok": True, "received_event_type": "user_voice", "message_uuid": receipt["uuid"], "index": receipt["index"], "history_epoch": epoch, "duration_ms": upload["duration_ms"], "client_request_id": upload_id}}
        STATE.chat_receipts[key] = ack
        await ws.send_json(ack)
        await ws.send_json({"type": "message.committed", "payload": {"character_id": character, "history_epoch": epoch, "latest_index": receipt["index"], "item": receipt}}); return
    elif phase != "abort":
        await ws.send_json({"type": "server_ack", "reply_to": obj.get("client_msg_id"), "payload": {"ok": False, "code": "BAD_MESSAGE", "retryable": False}}); return
    ack = {"type": "server_ack", "reply_to": obj.get("client_msg_id"), "payload": {"ok": True, "received_event_type": "user_voice"}}
    STATE.chat_receipts[key] = ack
    await ws.send_json(ack)


def frame(stream_id: int, seq: int, payload: bytes, final: bool = True) -> bytes:
    return struct.pack(">BBBIII", 1, 2, 1 if final else 0, stream_id, seq, len(payload)) + payload


async def call_ws(request: web.Request) -> web.WebSocketResponse:
    ws = web.WebSocketResponse(max_msg_size=16 * 1024 * 1024); await ws.prepare(request); STATE.call_clients.add(ws)
    await ws.send_json({"type": "system_ready", "payload": {"message": "WebSocket connected. Please send auth first.", "require_auth_before_chat": True}})
    username = None; call_id = str(uuid.uuid4()); server_seq = 0; stream_id = 1; response_id = str(uuid.uuid4()); active = False; call = None

    async def control(value: dict[str, Any]) -> None:
        nonlocal server_seq
        if call is not None: server_seq = call["seq"]
        server_seq += 1; value.update({"protocol": "call.v1", "seq": server_seq, "call_id": call_id})
        if call is not None:
            call["seq"] = server_seq; call["replay"].append((server_seq, json.dumps(value, separators=(",", ":"))))
        await ws.send_json(value)

    try:
        async for message in ws:
            if username is None:
                if message.type != WSMsgType.TEXT: continue
                obj = json.loads(message.data)
                if obj.get("type") != "user_auth": continue
                username = next((name for name, user in STATE.users.items() if user.get("message_token") and hmac.compare_digest(user["message_token"], obj.get("payload", {}).get("token", ""))), None)
                if not username: await ws.close(code=1008); break
                await ws.send_json({"type": "auth_ok", "reply_to": obj.get("client_msg_id"), "payload": {"message": "authentication successful", "capabilities": []}}); continue
            if message.type == WSMsgType.BINARY:
                data = message.data
                if len(data) < 15: await ws.close(code=1002, message=b"HEADER_TRUNCATED"); break
                version, route, flags, incoming_stream, seq, payload_length = struct.unpack(">BBBIII", data[:15])
                pcm = data[15:]
                if call is not None and STATE.call_drop_audio_frames:
                    STATE.call_drop_audio_frames -= 1; call["dropped_audio_frames"] += 1; continue
                if call is None or not active or version != 1 or route != 2 or flags & ~1 or incoming_stream != 0 or seq != call.get("client_seq", 1) + 1 or payload_length != len(pcm) or not 2 <= payload_length <= 16384 or payload_length % 2:
                    await ws.send_json({"protocol": "call.v1", "type": "error", "code": "INVALID_FIELD_VALUE", "message": "invalid call audio frame", "retryable": False}); await ws.close(code=1002); break
                call["client_seq"] = seq
                call["upload_audio_frames"] += 1; call["upload_audio_bytes"] += payload_length
                call["upload_headers"].append({"version": version, "route": route, "flags": flags, "stream_id": incoming_stream, "seq": seq, "payload_length": payload_length})
                call["upload_headers"] = call["upload_headers"][-256:]
                await ws.send_json({"protocol": "call.v1", "type": "ack", "call_id": call_id, "ack_seq": seq})
                continue
            if message.type != WSMsgType.TEXT: continue
            obj = json.loads(message.data); typ = obj.get("type")
            if active and typ in ("call.hangup", "playback.stopped", "playback.completed"):
                if obj.get("protocol") != "call.v1" or obj.get("call_id") != call_id or obj.get("seq") != call["client_seq"] + 1:
                    await ws.send_json({"protocol": "call.v1", "type": "error", "code": "INVALID_SEQ", "message": "control/audio must share client sequence", "retryable": False}); await ws.close(code=1002); break
                call["client_seq"] = obj["seq"]
            if typ == "call.start" and not active:
                if obj.get("protocol") != "call.v1" or obj.get("seq") != 1 or obj.get("audio", {}).get("encoding") != "pcm_s16le" or obj.get("audio", {}).get("sample_rate") != 16000 or obj.get("audio", {}).get("channels") != 1:
                    await ws.send_json({"protocol": "call.v1", "type": "error", "code": "INVALID_CALL_START", "message": "call.start must be the first ordered frame", "retryable": False, "request_type": "call.start", "request_seq": obj.get("seq")}); await ws.close(code=1002); break
                call = {"ws": ws, "username": username, "stream_id": stream_id, "response_id": response_id, "seq": 0, "client_seq": 1, "replay": [], "stopped": [], "completed": [], "active": True, "upload_audio_frames": 0, "upload_audio_bytes": 0, "upload_headers": [], "start": obj, "resumes": 0, "hangups": [], "dropped_audio_frames": 0}
                STATE.calls[call_id] = call; active = True
                await control({"type": "call.state", "client_request_id": obj.get("client_request_id"), "state": "preparing"})
                await ws.send_json({"protocol": "call.v1", "type": "ack", "call_id": call_id, "ack_seq": 1})
                await control({"type": "call.active", "connected_at_ms": int(time.time() * 1000)})
                stream_seq = server_seq + 1
                await control({"type": "audio.stream_started", "audio_route": "CALL", "stream_id": stream_id, "response_id": response_id, "encoding": "pcm_s16le", "sample_rate": 24000, "channels": 1})
                server_seq += 1; audio_frame = frame(stream_id, server_seq, pcm_sine()[:2400], True); call["seq"] = server_seq; call["replay"].append((server_seq, audio_frame)); call["stream_first_seq"] = stream_seq
                if not STATE.call_hold_audio: await ws.send_bytes(audio_frame)
            elif typ == "call.resume" and not active:
                call_id = obj.get("call_id", ""); call = STATE.calls.get(call_id)
                if not call or call["username"] != username or not call.get("active"):
                    await ws.send_json({"protocol": "call.v1", "type": "error", "code": "CALL_NOT_FOUND", "message": "call is unavailable", "retryable": False, "call_id": call_id}); await ws.close(code=1008); break
                cursor = int(obj.get("last_contiguous_server_seq", 0)); ws_old = call.get("ws");
                if ws_old is not None and not ws_old.closed: await ws_old.close(code=1008, message=b"resumed elsewhere")
                call["ws"] = ws; active = True; server_seq = call["seq"]
                call["resumes"] += 1
                await ws.send_json({"protocol": "call.v1", "type": "call.resumed", "call_id": call_id, "character_id": "luotianyi", "last_contiguous_client_seq": call["client_seq"], "last_contiguous_server_seq": cursor})
                for replay_seq, packet in call["replay"]:
                    if replay_seq > cursor:
                        if isinstance(packet, bytes): await ws.send_bytes(packet)
                        else: await ws.send_str(packet)
            elif typ == "call.hangup" and active:
                call["hangups"].append(obj)
                if not STATE.call_drop_ended: await control({"type": "call.ended", "outcome": "connected", "end_reason": "user_hangup", "active_duration_ms": 0})
                active = False; call["active"] = False
            elif typ == "playback.stopped" and active:
                call["stopped"].append(obj); await ws.send_json({"protocol": "call.v1", "type": "ack", "call_id": call_id, "ack_seq": obj.get("seq", 0)})
            elif typ == "playback.completed" and active:
                call["completed"].append(obj); await ws.send_json({"protocol": "call.v1", "type": "ack", "call_id": call_id, "ack_seq": obj.get("seq", 0)})
            elif typ == "ack":
                call["client_ack"] = max(call.get("client_ack", 0), int(obj.get("ack_seq", 0)))
            elif typ == "nack":
                wanted = int(obj.get("missing_seq", 0));
                for replay_seq, packet in call["replay"]:
                    if replay_seq == wanted:
                        if isinstance(packet, bytes): await ws.send_bytes(packet)
                        else: await ws.send_str(packet)
                        break
    finally:
        STATE.call_clients.discard(ws)
        if call is not None and call.get("ws") is ws: call["ws"] = None
    return ws


async def trigger_call_interrupt(request: web.Request) -> web.Response:
    options = await request.json() if request.can_read_body else {}
    interrupted = 0
    for call_id, call in list(STATE.calls.items()):
        ws = call.get("ws")
        if ws is None or ws.closed or not call.get("active"): continue
        call["seq"] += 1; seq = call["seq"]
        packet = {"protocol": "call.v1", "type": "playback.stop", "seq": seq, "call_id": call_id, "response_id": call["response_id"], "stream_id": call["stream_id"], "retire_server_seq": {"from": call.get("stream_first_seq", 3), "through": max(call.get("stream_first_seq", 3), seq - 1)}, "reason": "user_interrupted"}
        call["replay"].append((seq, json.dumps(packet, separators=(",", ":")))); await ws.send_json(packet)
        interrupted += 1
        if options.get("replay_tombstoned"):
            # Deliberately send stale audio with a fresh sequence to test stream tombstones.
            call["seq"] += 1
            stale = frame(call["stream_id"], call["seq"], pcm_sine()[:640])
            call["replay"].append((call["seq"], stale)); await ws.send_bytes(stale)
    return web.json_response({"ok": True, "interrupted": interrupted})


async def health(request: web.Request) -> web.Response:
    calls = {key: {field: call[field] for field in ("active", "client_seq", "seq", "upload_audio_frames", "upload_audio_bytes", "upload_headers", "stopped", "completed", "start", "resumes", "hangups", "dropped_audio_frames")} for key, call in STATE.calls.items()}
    return web.json_response({"ok": True, "service": "mock_agentluo", "active_chat": len(STATE.chat_clients), "active_calls": len(STATE.call_clients), "voice_completed": STATE.voice_completed, "chat_pings": STATE.chat_pings, "chat_typing": STATE.chat_typing, "requests": STATE.requests, "calls": calls,
                              "avatar_304": STATE.avatar_304, "avatar_sync_rejections_remaining": STATE.avatar_sync_rejections, "llm_responses": STATE.llm_responses, "llm_modes": STATE.llm_modes,
                              "llm_requests": {key: {k: v for k, v in value.items() if k != "ws"} for key, value in STATE.llm_requests.items()}, "openai_active": STATE.openai_active, "openai_cancelled": STATE.openai_cancelled,
                              "call_audio_frames": sum(call["upload_audio_frames"] for call in STATE.calls.values()), "call_audio_bytes": sum(call["upload_audio_bytes"] for call in STATE.calls.values()), "playback_stopped": sum(len(call["stopped"]) for call in STATE.calls.values()), "playback_completed": sum(len(call["completed"]) for call in STATE.calls.values())})
async def require_agreement(request: web.Request) -> web.Response:
    body = await request.json(); STATE.require_agreement = body.get("required", True)
    STATE.agreement_version = body.get("version", STATE.agreement_version)
    return web.json_response({"require_acceptance": STATE.require_agreement})


async def seed_history(request: web.Request) -> web.Response:
    body = await request.json(); username = body["username"]; character = body.get("character_id", "luotianyi")
    state = STATE.history_state(STATE.user(username), character); rows = []
    for i in range(int(body.get("count", 1))):
        item = STATE.commit(username, character, "text", f"seed-{i}", str(uuid.uuid4()))
        if body.get("sparse"): state["latest"] += 1; item["index"] = state["latest"]
        rows.append(item)
    return web.json_response({"items": rows, "history_epoch": state["epoch"], "latest_index": state["latest"]})


async def seed_media(request: web.Request) -> web.Response:
    body = await request.json(); STATE.media[body["uuid"]] = {"data": base64.b64decode(body["data"]), "mime": body.get("mime", "audio/wav")}
    return web.json_response({"ok": True})


async def control(request: web.Request) -> web.Response:
    body = await request.json()
    STATE.register_decrypt_failures = int(body.get("register_decrypt_failures", STATE.register_decrypt_failures))
    STATE.history_delay = float(body.get("history_delay", STATE.history_delay))
    STATE.chat_nacks = int(body.get("chat_nacks", STATE.chat_nacks))
    STATE.chat_nack_retryable = bool(body.get("chat_nack_retryable", STATE.chat_nack_retryable))
    STATE.chat_drop_acks = int(body.get("chat_drop_acks", STATE.chat_drop_acks))
    STATE.chat_duplicate_packets = bool(body.get("chat_duplicate_packets", STATE.chat_duplicate_packets))
    STATE.chat_stream_audio = bool(body.get("chat_stream_audio", STATE.chat_stream_audio))
    STATE.chat_auth_errors = int(body.get("chat_auth_errors", STATE.chat_auth_errors))
    STATE.call_hold_audio = bool(body.get("call_hold_audio", STATE.call_hold_audio))
    STATE.call_drop_ended = bool(body.get("call_drop_ended", STATE.call_drop_ended))
    STATE.call_drop_audio_frames = int(body.get("call_drop_audio_frames", STATE.call_drop_audio_frames))
    STATE.avatar_sync_rejections = int(body.get("avatar_sync_rejections", STATE.avatar_sync_rejections))
    STATE.avatar_sync_rejection_status = int(body.get("avatar_sync_rejection_status", STATE.avatar_sync_rejection_status))
    STATE.reset_busy = bool(body.get("reset_busy", STATE.reset_busy))
    STATE.commit_fail = bool(body.get("commit_fail", STATE.commit_fail))
    STATE.llm_cancel_after_delta = bool(body.get("llm_cancel_after_delta", STATE.llm_cancel_after_delta))
    STATE.openai_delay = float(body.get("openai_delay", STATE.openai_delay))
    STATE.openai_status = int(body.get("openai_status", STATE.openai_status))
    if body.get("disconnect_chat"):
        for ws in list(STATE.chat_clients): await ws.close()
    return web.json_response({"ok": True})


@web.middleware
async def count_requests(request: web.Request, handler):
    STATE.requests[request.path] = STATE.requests.get(request.path, 0) + 1
    return await handler(request)
async def epoch_reset(request: web.Request) -> web.Response:
    for state in STATE.history.values(): state["epoch"] = str(uuid.uuid4()); state["latest"] = 0; state["items"] = []
    return web.json_response({"ok": True})


def create_app() -> web.Application:
    app = web.Application(middlewares=[count_requests], client_max_size=32 * 1024 * 1024); r = app.router
    r.add_post("/preference/get", preference); r.add_post("/preference/overwrite", preference)
    r.add_get("/avatars", avatars); r.add_put("/avatars/{side}", avatar_upload)
    r.add_get("/user/data/export", data_export); r.add_post("/user/data/import/preview", import_preview); r.add_post("/user/data/import/commit", import_commit)
    r.add_get("/user/data/backups/{backup_id}", backup_download); r.add_post("/user/data/reset", data_reset)
    r.add_get("/llm/client-model-types", client_model_types); r.add_post("/mock_openai/v1/chat/completions", mock_openai)
    r.add_get("/auth/public_key", public_key); r.add_post("/auth/login", auth_login); r.add_post("/auth/auto_login", auth_auto_login); r.add_post("/auth/register", auth_register); r.add_post("/auth/reset_account", auth_reset); r.add_get("/auth/agreement/policy", agreement_policy); r.add_get("/auth/agreement", agreement); r.add_post("/auth/agreement/accept", agreement_accept)
    r.add_get("/history/state", history_state); r.add_get("/history", history); r.add_post("/media/status", media_status); r.add_get("/media/messages/{uuid}/{purpose}", media_download)
    r.add_get("/dynamics", dynamics); r.add_post("/dynamics", dynamics_post); r.add_get("/dynamics/unread", dynamics_unread); r.add_post("/dynamics/read", dynamics_read); r.add_get("/dynamics/{id}/comments", comments); r.add_post("/dynamics/{id}/comments", comment_post); r.add_get("/call/capability", capability)
    r.add_get("/chat_ws", chat_ws); r.add_get("/call_ws", call_ws); r.add_get("/__mock/health", health); r.add_post("/__mock/require_agreement", require_agreement); r.add_post("/__mock/trigger_epoch_reset", epoch_reset); r.add_post("/__mock/trigger_call_interrupt", trigger_call_interrupt)
    r.add_post("/__mock/seed_history", seed_history); r.add_post("/__mock/seed_media", seed_media); r.add_post("/__mock/control", control)
    return app


def main() -> None:
    parser = argparse.ArgumentParser(); parser.add_argument("--host", default="127.0.0.1"); parser.add_argument("--port", type=int, default=18765); parser.add_argument("--ready-file"); args = parser.parse_args()
    if not args.ready_file: web.run_app(create_app(), host=args.host, port=args.port); return
    async def serve():
        runner = web.AppRunner(create_app()); await runner.setup()
        site = web.TCPSite(runner, args.host, args.port); await site.start()
        # The test uses port=0: publish the port only after the socket is bound.
        ready = Path(args.ready_file); temporary = ready.with_suffix(".tmp")
        temporary.write_text(str(site._server.sockets[0].getsockname()[1]), encoding="ascii"); temporary.replace(ready)
        try: await asyncio.Event().wait()
        finally: await runner.cleanup()
    asyncio.run(serve())


if __name__ == "__main__": main()
