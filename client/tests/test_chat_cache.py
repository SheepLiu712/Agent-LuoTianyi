"""桌面真实缓存与清理确认交互，使用临时 SQLite 和媒体文件。"""

import time
from types import SimpleNamespace

import pytest
from PySide6.QtWidgets import QApplication, QMessageBox
from agentluo_cache.cache import LocalChatCache, CacheInvalidated
from src.gui.cache_dialog import CacheDialog
from src.network.network_client import NetworkClient


@pytest.fixture
def app():
    return QApplication.instance() or QApplication([])


def wait(app, predicate):
    deadline = time.monotonic() + 5
    while not predicate():
        app.processEvents()
        if time.monotonic() > deadline:
            raise AssertionError("后台缓存操作未完成")
        time.sleep(0.005)


def test_cleanup_requires_confirmation_and_preserves_tts(app, tmp_path, monkeypatch):
    local = LocalChatCache(tmp_path, "https://server", "user")
    local.apply_state({"history_epoch": "epoch", "latest_index": 1}, local.generation)
    local.apply_message(
        {
            "history_epoch": "epoch",
            "item": {"uuid": "m", "index": 1, "source": "user", "type": "text", "content": "hello"},
        }
    )
    image = local.store_media("m", "image", b"image", local.generation)
    tts = local.store_media("tts", "assistant_tts", b"tts", local.generation)

    def action(name, **params):
        if name == "stats":
            return local.stats()
        if name == "clear":
            return local.clear(**params)
        return local.set_limit(params["mib"])

    dialog = CacheDialog(SimpleNamespace(cache_action=action))
    dialog.show()
    wait(app, lambda: dialog.clear_button.isEnabled())
    assert [dialog.mode.itemText(i) for i in range(dialog.mode.count())] == [
        "超过6个月未使用",
        "超过3个月未使用",
        "超过1个月未使用",
        "全部",
    ]
    dialog.mode.setCurrentIndex(3)
    monkeypatch.setattr(QMessageBox, "question", lambda *args: QMessageBox.StandardButton.No)
    dialog.clear_button.click()
    wait(app, lambda: dialog.clear_button.isEnabled())
    assert image.exists() and tts.exists()
    monkeypatch.setattr(QMessageBox, "question", lambda *args: QMessageBox.StandardButton.Yes)
    monkeypatch.setattr(QMessageBox, "information", lambda *args: None)
    dialog.all_button.click()
    wait(app, lambda: dialog.clear_button.isEnabled() and local.stats()["message_count"] == 0)
    assert not image.exists() and tts.read_bytes() == b"tts"
    dialog.close()
    local.close()


def test_cached_history_survives_restart_and_delayed_ui_batch_is_invalidated(tmp_path, monkeypatch):
    monkeypatch.setenv("LOCALAPPDATA", str(tmp_path))
    calls = []

    def request(method, url, **kwargs):
        calls.append(url)
        if url.endswith("/history/state"):
            body = {"user_id": "user", "history_epoch": "epoch", "latest_index": 1}
        else:
            body = {
                "history_epoch": "epoch",
                "items": [
                    {
                        "uuid": "m",
                        "index": 1,
                        "source": "user",
                        "type": "text",
                        "content": "hello",
                        "timestamp": "2026-11-29 10:00:00",
                        "media": [],
                    }
                ],
                "covered_range": {"after_index": 0, "through_index": 1},
            }
        return SimpleNamespace(status_code=200, json=lambda: body, raise_for_status=lambda: None)

    def create():
        network = NetworkClient("https://server")
        network.user_id = "user"
        network.message_token = "token"
        network.session = SimpleNamespace(request=request)
        network.ws_transport._chat_ready_event.set()
        return network

    first = create()
    items, _ = first.get_cached_history()
    assert items[0].content == "hello"
    items.release()
    first.close_cache()
    second = create()
    items, _ = second.get_cached_history()
    assert sum(url.endswith("/history") for url in calls) == 1
    second.cache_action("clear", mode="all", apply=True)
    with pytest.raises(CacheInvalidated):
        items.validate()
    items.release()
    second.close_cache()
    with pytest.raises(PermissionError):
        second._ensure_cache()


def test_stopped_voice_can_be_deleted_by_cache_cleanup(app, tmp_path):
    from pathlib import Path
    from PySide6.QtMultimedia import QMediaPlayer
    from src.gui.cached_voice_player import CachedVoicePlayer

    local = LocalChatCache(tmp_path, "https://server", "user")
    local.apply_state({"history_epoch": "epoch", "latest_index": 0}, local.generation)
    audio = Path(__file__).resolve().parents[2] / "app/__tests__/fixtures/voice-cache.m4a"
    path = local.store_media("voice", "user_audio", audio.read_bytes(), local.generation, ".m4a", pin=True)
    cache = SimpleNamespace(local=local)
    player = CachedVoicePlayer(SimpleNamespace())
    player.current = ("voice", None, cache)
    player.accept(player.generation, path, cache)
    wait(app, lambda: player.player.mediaStatus() != QMediaPlayer.MediaStatus.LoadingMedia)
    player.stop()
    local.clear("media", apply=True)
    assert not path.exists()
    local.close()
