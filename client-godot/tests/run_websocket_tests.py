"""Real sockets on loopback; fixture rejects incompatible authentication and retry IDs."""
import argparse
import base64
from support.wave_samples import tone
import json
import importlib.util
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import sys
from websockets.sync.server import serve
from websockets.exceptions import ConnectionClosed

PROJECT = Path(__file__).resolve().parents[1]

# Deliberately failing TLS/WebSocket fixtures make Godot's engine print these
# diagnostics; they are expected evidence, not test failures.
EXPECTED_TLS_DIAGNOSTICS = (
    "ERROR: TLS handshake error: ",
    "ERROR: Invalid status code. Got: '400', expected '101'.",
    "ERROR: Invalid response headers.",
)


def configure_utf8_console():
    for stream in (sys.stdout, sys.stderr):
        reconfigure = getattr(stream, "reconfigure", None)
        if reconfigure is not None:
            try:
                reconfigure(encoding="utf-8", errors="replace")
            except (LookupError, ValueError):
                pass


def drop_expected_tls_diagnostics(script, output):
    if not script.endswith("test_tls_diagnostics.gd"):
        return output
    kept = []
    dropped = 0
    for line in output.splitlines():
        if line.startswith(EXPECTED_TLS_DIAGNOSTICS):
            dropped += 1
            continue
        kept.append(line)
    if dropped:
        print("note: ignored %d expected failure diagnostics from the offline TLS fixtures" % dropped)
    return "\n".join(kept)


def check_reply_fixtures(replies):
    # Consume the same wire fixtures with the existing Python client's real parser.
    spec = importlib.util.spec_from_file_location("contract_event_types", PROJECT.parent / "client/src/network/event_types.py")
    wire = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = wire
    spec.loader.exec_module(wire)
    for event in replies:
        parsed = wire.parse_server_message(json.dumps(event))
        assert parsed.event_type is not None
        if event["type"] == "agent_message":
            normalized = wire.normalize_agent_message(parsed)
            assert normalized.uuid == event["payload"]["uuid"]
            assert normalized.display_in_chat == event["payload"]["display_in_chat"]
            assert normalized.is_ephemeral == event["payload"]["is_ephemeral"]
            assert wire.is_audio_terminal(normalized) == event["payload"]["is_final_package"]


def check_result(result, output, errors, script, dropped_ids, rejected_connections, typing_lengths):
    if result.returncode != 0 or "ERROR:" in output or "FAIL:" in output or ": FAIL" in output or ": PASS" not in output or errors:
        raise RuntimeError("WebSocket contract failed (exit %s): %s %r" % (result.returncode, result.stderr, errors))
    check_deliveries(script, dropped_ids, rejected_connections, typing_lengths)

def check_deliveries(script, dropped_ids, rejected_connections, typing_lengths):
    if script == "res://tests/test_websocket_transport.gd":
        assert len(dropped_ids) == 2, "expected original and retry"
        assert len(rejected_connections) == 1, "rejected credentials reconnected"
    if script == "res://tests/test_live_chat.gd":
        assert typing_lengths == [2, 0], f"typing lengths not delivered: {typing_lengths}"


def run(godot, script="res://tests/test_websocket_transport.gd", gpu=False):
    errors = []
    dropped_ids = []
    rejected_connections = []
    typing_lengths = []
    ready_attempts = {}
    lock = threading.Lock()
    replies = json.loads((PROJECT / "tests/fixtures/chat/reply_events.json").read_text(encoding="utf-8"))
    check_reply_fixtures(replies)

    def validate_auth(auth):
        assert auth["type"] == "user_auth", "wrong auth event"
        assert set(auth) == {"type", "payload", "client_msg_id", "ts", "reply_to"}, "envelope mismatch"
        fields = auth["payload"]
        assert fields["token"] in {"message-test", "rotated-message"}, "message token required"
        assert fields["capabilities"] == ["negative_ack_v1"], "negative ACK capability missing"
        return fields

    def reject_auth(socket, send, username, fields, auth):
        if username == "reject" and fields["token"] == "message-test":
            rejected_connections.append(1)
            send("auth_error", {"code": "INVALID_TOKEN", "message": "never show raw error"}, auth["client_msg_id"])
            socket.recv(timeout=3)  # Like the server, keep failed auth open until the client leaves.
            return True
        if username == "policy":
            send("auth_error", {"code": "AUTH_ATTEMPTS_EXCEEDED"}, auth["client_msg_id"])
            socket.recv(timeout=3)
            return True
        if username == "slow":
            try:
                socket.recv(timeout=3)
            except TimeoutError:
                pass
            return True
        return False

    def receive_typing(packet):
        payload = packet["payload"]
        if set(payload) != {"text_length"} or not isinstance(payload["text_length"], int) or payload["text_length"] < 0:
            errors.append("typing payload mismatch")
        else:
            typing_lengths.append(payload["text_length"])

    def reply_audio(socket, send, packet):
        mode = packet["payload"]["message"]
        def audio_reply(uuid, data, final, **extra):
            send("agent_message", {"uuid": uuid, "text": uuid, "audio": base64.b64encode(data).decode(),
                                   "is_final_package": final, **extra})
        if mode == "stream":
            first = tone(.8)
            audio_reply("voice-first", first[:17], False, expression="微笑脸")
            audio_reply("voice-first", first[17:6401], False)
            audio_reply("voice-second", tone(.15, 48000), True, expression="normal")
            audio_reply("voice-first", first[6401:], True)
        elif mode == "hidden":
            audio_reply("voice-hidden", tone(.25), True, display_in_chat=False, is_ephemeral=True)
        elif mode == "bad":
            audio_reply("voice-bad", b"bad wav", True)
        elif mode == "stop":
            audio_reply("stop-initial", tone(.5), False)
            audio_reply("stop-next", tone(.15), True)
            continuation = json.loads(socket.recv(timeout=3))
            assert continuation["type"] == "user_text" and continuation["payload"]["message"] == "continue"
            send("server_ack", {"ok": True}, continuation["client_msg_id"])
            send("agent_message", {"uuid": "stop-initial", "text": "stop-final", "audio": "", "is_final_package": True})
        elif mode == "disconnect":
            audio_reply("voice-disconnect", tone(.8), False)
            # Let Godot consume the audio frame before closing the connection.
            socket.recv(timeout=3)
            socket.close(1012)

    def receive_text(socket, send, username, packet):
        if username == "drop":
            with lock:
                dropped_ids.append(packet["client_msg_id"])
                if len(dropped_ids) == 1:
                    socket.close(1012, "fixture restart")
                    return True
                assert len(set(dropped_ids)) == 1, "retry changed client_msg_id"
        send("server_ack", {"ok": True}, packet["client_msg_id"])
        if username == "visual":
            send("agent_message", {"uuid": "visual-voice", "text": "辛苦啦，先让自己休息一下吧。\n我在这里陪着你，想说什么都可以。", "audio": base64.b64encode(tone(2.4)).decode(), "is_final_package": True, "expression": "微笑脸"})
            return False
        if username == "audio":
            reply_audio(socket, send, packet)
            return False
        if username == "conversation":
            assert packet["payload"]["llm_mode"] == {"types": [], "stream": True}
            for event in replies:
                socket.send(json.dumps(event))
            return False
        send("agent_message", {"uuid": "reply-test", "text": "收到", "audio": None,
                               "expression": "normal", "is_final_package": True})
        return False

    def receive_packet(socket, send, username, packet):
        if packet["type"] == "hb_ping":
            send("hb_pong", packet["payload"], packet["client_msg_id"])
            send("heartbeat_seen", packet["payload"])
        elif packet["type"] == "user_touch" and username == "touch":
            assert set(packet["payload"]) == {"touch_area", "touch_count", "time_since_last_sent_touch"}
            assert set(packet["payload"]["touch_area"]) <= {"头", "手", "身体"}
            send("server_ack", {"ok": True}, packet["client_msg_id"])
            send("touch_seen", packet["payload"])
        elif packet["type"] == "user_typing":
            receive_typing(packet)
        elif packet["type"] == "user_text":
            return receive_text(socket, send, username, packet)
        elif packet["type"] == "user_voice":
            send("server_ack", {"ok": True}, packet["client_msg_id"])
        return False

    def begin_chat(socket, send, username):
        if username in {"runtime-close", "runtime-busy"}:
            assert socket.ping().wait(2), "client must observe the open socket before temporary close"
        if username == "runtime-close":
            socket.close(1013, "SYSTEM_RUNTIME_NOT_READY")
            return False
        if username == "runtime-busy":
            send("error", {"code": "SYSTEM_RUNTIME_NOT_READY"})
            socket.recv(timeout=3)
            return False
        if username == "ready-retry":
            with lock:
                ready_attempts[username] = ready_attempts.get(username, 0) + 1
                held = ready_attempts[username] == 1
            if held:
                socket.recv(timeout=3)
                return False
        if username in {"ready-delay", "ready-retry"}:
            try:
                socket.recv(timeout=.2)
            except TimeoutError:
                pass
            else:
                raise AssertionError("business/control frame sent before chat.ready")
        send("chat.ready", {"character_id": "luotianyi", "interaction_id": "fixture-" + username,
                            "schema_version": 1})
        return True

    def handler(socket):
        def send(kind, payload, reply_to=None):
            socket.send(json.dumps({"type": kind, "payload": payload, "reply_to": reply_to, "ts": 0}))

        try:
            assert socket.request.path == "/prefix/chat_ws", "prefix missing"
            send("system_ready", {"require_auth_before_chat": True})
            auth = json.loads(socket.recv(timeout=3))
            fields = validate_auth(auth)
            username = fields["username"]
            if reject_auth(socket, send, username, fields, auth): return
            send("auth_ok", {"capabilities": ["negative_ack_v1"]}, auth["client_msg_id"])
            if not begin_chat(socket, send, username): return
            if username == "bad":
                socket.send("[]")
                socket.recv(timeout=3)
                return
            for raw in socket:
                packet = json.loads(raw)
                if receive_packet(socket, send, username, packet): return
        except ConnectionClosed:
            pass
        except Exception as error:
            errors.append(str(error))

    with serve(handler, "127.0.0.1", 0, max_size=8 * 1024 * 1024) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            port = server.socket.getsockname()[1]
            # Keep each socket contract independent from persisted Godot
            # credentials and per-user settings. Temporary roots are removed
            # even when Godot times out or the fixture fails.
            with tempfile.TemporaryDirectory(prefix="agentluo-websocket-") as isolated:
                appdata = Path(isolated) / "appdata"
                local_appdata = Path(isolated) / "localappdata"
                appdata.mkdir()
                local_appdata.mkdir()
                result = subprocess.run([godot, *([] if gpu else ["--headless"]), "--path", str(PROJECT), "--script",
                                         script],
                                        env={**os.environ, "APPDATA": str(appdata), "LOCALAPPDATA": str(local_appdata),
                                             "GODOT_TEST_SERVER": f"http://127.0.0.1:{port}"},
                                        capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=45)
            output = drop_expected_tls_diagnostics(script, result.stdout + result.stderr)
            print(output)
            check_result(result, output, errors, script, dropped_ids, rejected_connections, typing_lengths)
        finally:
            server.shutdown()
            thread.join(timeout=3)
    print("Loopback WebSocket contract: PASS")


if __name__ == "__main__":
    configure_utf8_console()
    parser = argparse.ArgumentParser()
    parser.add_argument("--godot", required=True)
    parser.add_argument("--script", default="res://tests/test_websocket_transport.gd")
    parser.add_argument("--gpu", action="store_true", help="Use native window for screenshot/layout checks")
    args = parser.parse_args()
    run(args.godot, args.script, args.gpu)
