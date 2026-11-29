"""通过可观察请求验证重启复用与语音懒加载。"""

import threading
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from types import SimpleNamespace

import pytest
import requests

from agentluo_cache.cache import CacheInvalidated
from agentluo_cache.cached_history import CachedHistory


@pytest.mark.parametrize("custom_directory", [False, True])
def test_upgrade_imports_verified_legacy_tts_and_preserves_originals(tmp_path, monkeypatch, custom_directory):
    from cli_client.network.network_client import NetworkClient
    from cli_client.session.headless_session import HeadlessSession

    monkeypatch.chdir(tmp_path)
    monkeypatch.setenv("LOCALAPPDATA", str(tmp_path / "profile"))
    directory = tmp_path / ("custom-audio" if custom_directory else "temp/tts_output")
    directory.mkdir(parents=True)
    original = directory / "reply.wav"
    original.write_bytes(b"legacy-tts")
    index = directory / "index.json"
    index.write_bytes(b'{"reply":"reply.wav","unknown":"unknown.wav"}')
    server = Server()
    server.items = [{"uuid": "reply", "index": 1, "source": "agent", "type": "text", "content": "reply", "media": []}]

    def open_session():
        net = NetworkClient("https://test")
        net.user_id = "user"
        net.message_token = "token"
        net.session = server
        session = HeadlessSession(
            "https://test", network_client=net, audio_output_dir=directory if custom_directory else None
        )
        return net, session

    net, session = open_session()
    assert net.cached_reply("reply") is None
    net._ensure_cache().page()
    local = net._ensure_cache().local
    with monkeypatch.context() as failure:

        def reject_copy(*args, **kwargs):
            raise OSError("disk full")

        failure.setattr(local, "store_media", reject_copy)
        with pytest.raises(OSError, match="disk full"):
            session.get_reply("reply")
        assert original.read_bytes() == b"legacy-tts"
        assert index.read_bytes() == b'{"reply":"reply.wav","unknown":"unknown.wav"}'
    reply = session.get_reply("reply")
    assert reply.audio_path != str(original)
    from pathlib import Path

    assert Path(reply.audio_path).read_bytes() == original.read_bytes()
    assert net.cached_reply("unknown") is None
    session.close()
    net, session = open_session()
    try:
        assert session.get_reply("reply").audio_path == reply.audio_path
        net.cache_action("clear", mode="all", apply=True)
        assert net.cached_reply("reply") is None
        net._ensure_cache().page()
        assert session.get_reply("reply").audio_path == reply.audio_path
        local = net._ensure_cache().local
        local.apply_state({"history_epoch": "next", "latest_index": 1}, local.generation)
        assert net.cached_reply("reply") is None
        local.apply_message({"history_epoch": "next", "item": server.items[0]})
        assert session.get_reply("reply").audio_path == reply.audio_path
        assert original.read_bytes() == b"legacy-tts"
        assert index.read_bytes() == b'{"reply":"reply.wav","unknown":"unknown.wav"}'
    finally:
        session.close()


class Server:
    def __init__(self):
        self.calls = Counter()
        self.offline = False
        self.items = [
            {
                "uuid": "voice",
                "index": 1,
                "source": "user",
                "type": "audio",
                "content": "[语音消息]",
                "timestamp": "2026-11-28 12:00:00.123456",
                "media": [{"purpose": "user_audio", "available": True, "duration_ms": 1000}],
            }
        ]

    def request(self, method, url, **kwargs):
        path = url.removeprefix("https://test")
        self.calls[path] += 1
        assert kwargs["headers"]["Authorization"] == "Bearer token"
        if self.offline:
            raise requests.ConnectionError("服务器不可达")
        if path == "/history/state":
            body = {"history_epoch": "epoch", "latest_index": len(self.items), "user_id": "user"}
        elif path == "/history":
            params = kwargs["params"]
            rows = [item for item in self.items if params["after_index"] < item["index"] <= params["through_index"]]
            body = {
                "history_epoch": "epoch",
                "items": rows,
                "covered_range": {"after_index": params["after_index"], "through_index": params["through_index"]},
            }
        elif path == "/media/status":
            body = {"items": [{**item, "available": True} for item in kwargs["json"]["items"]]}
        else:
            assert path == "/media/messages/voice/user_audio"
            body = {}
        return SimpleNamespace(
            status_code=200,
            raise_for_status=lambda: None,
            json=lambda: body,
            headers={"content-type": "audio/mp4"},
            content=b"voice bytes",
        )


def network(server):
    return SimpleNamespace(
        base_url="https://test", user_id="user", message_token="token", session=server, verify_ssl=True
    )


def test_clear_invalidates_media_requests_waiting_for_another_download(tmp_path, monkeypatch):
    server = Server()
    cached = CachedHistory(network(server), root=tmp_path)
    waiting = threading.Event()
    cleared = threading.Event()
    gate = threading.Lock()
    gate.acquire()

    class QueuedMediaLock:
        def __enter__(self):
            waiting.set()
            gate.acquire()

        def __exit__(self, *args):
            gate.release()

    cached._media_locks[("voice", "user_audio")] = QueuedMediaLock()
    original_clear = cached.local.clear

    def clear_local(*args, **kwargs):
        result = original_clear(*args, **kwargs)
        cleared.set()
        return result

    monkeypatch.setattr(cached.local, "clear", clear_local)
    try:
        with ThreadPoolExecutor(max_workers=2) as workers:
            old_request = workers.submit(cached.media, "voice", "user_audio")
            try:
                assert waiting.wait(2), "media request did not reach the download queue"
                cleanup = workers.submit(cached.clear, "media", apply=True)
                assert cleared.wait(2), "clear did not invalidate old media requests"
            finally:
                gate.release()
            cleanup.result(timeout=2)
            with pytest.raises(CacheInvalidated):
                old_request.result(timeout=2)
        assert cached.local.stats()["media_bytes"]["user_audio"] == 0
        assert server.calls["/media/messages/voice/user_audio"] == 0
        # Only a new, explicit request after clearing may restore the media.
        restored = cached.media("voice", "user_audio")
        assert restored.read_bytes() == b"voice bytes"
        cached.local.unpin(restored)
    finally:
        cached.local.close()


def test_restart_reuses_messages_and_only_play_downloads_audio(tmp_path):
    server = Server()
    first = CachedHistory(network(server), root=tmp_path)
    items, _, _ = first.page()
    assert first.status(items)[("voice", "user_audio")]["available"]
    assert server.calls["/media/messages/voice/user_audio"] == 0
    first.local.close()
    second = CachedHistory(network(server), root=tmp_path)
    try:
        second.page()
        assert server.calls["/history"] == 1
        path = second.media("voice", "user_audio")
        assert path.read_bytes() == b"voice bytes"
        second.local.unpin(path)
        second.media("voice", "user_audio")
        assert server.calls["/media/messages/voice/user_audio"] == 1
        server.items.append({**server.items[0], "uuid": "new", "index": 2})
        items, _, _ = second.page()
        assert [item["uuid"] for item in items] == ["voice", "new"]
        assert server.calls["/history"] == 2
    finally:
        second.local.close()


def test_login_required_and_logged_in_network_loss_keeps_visible_cache(tmp_path):
    server = Server()
    current = network(server)
    cached = CachedHistory(current, root=tmp_path)
    try:
        cached.page()
        server.offline = True
        items, _, _ = cached.page()
        assert items[0]["uuid"] == "voice"
        assert "服务器不可达" in cached.sync_error
        current.message_token = None
        with pytest.raises(PermissionError):
            cached.page()
        with pytest.raises(PermissionError):
            CachedHistory(current, root=tmp_path)
    finally:
        cached.local.close()
