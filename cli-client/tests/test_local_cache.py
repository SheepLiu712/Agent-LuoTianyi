import time

import pytest

from cli_client.cache import CacheInvalidated, LocalChatCache
from cli_client.cli.commands import parse_command


def cache(tmp_path):
    result = LocalChatCache(tmp_path, "https://example.test", "user")
    result.apply_state(
        {"history_epoch": "epoch", "latest_index": 100}, result.generation
    )
    return result


def page(lo, hi):
    return {
        "history_epoch": "epoch",
        "items": [
            {
                "uuid": str(index),
                "index": index,
                "type": "text",
                "content": str(index),
                "media": [],
            }
            for index in range(lo + 1, hi + 1)
        ],
        "covered_range": {"after_index": lo, "through_index": hi},
    }


def test_reopen_reuses_complete_recent_page_but_preserves_middle_gap(tmp_path):
    local = cache(tmp_path)
    local.apply_page(page(0, 10), local.generation)
    local.apply_page(page(90, 100), local.generation)
    local.close()
    local = LocalChatCache(tmp_path, "https://example.test", "user")
    try:
        items, missing = local.page(10)
        assert [item["index"] for item in items] == list(range(91, 101))
        assert missing is None
        _, missing = local.page(20)
        assert missing == (10, 90)
    finally:
        local.close()


def test_image_retry_after_restart_allows_new_preview_path_but_rejects_changed_bytes(
    tmp_path,
):
    local = cache(tmp_path)
    body = {
        "type": "user_image",
        "payload": {"image_base64": "same-bytes", "image_client_path": "first.png"},
    }
    local.save_pending("image-request", body)
    local.close()
    local = LocalChatCache(tmp_path, "https://example.test", "user")
    try:
        body["payload"]["image_client_path"] = "new-preview.png"
        local.save_pending("image-request", body)
        body["payload"]["image_base64"] = "changed-bytes"
        with pytest.raises(ValueError, match="不同内容"):
            local.save_pending("image-request", body)
    finally:
        local.close()


@pytest.mark.parametrize("mode", ["older-6m", "older-3m", "older-1m", "media", "all"])
def test_clear_preview_cancel_and_confirm_preserve_tts_and_pending(tmp_path, mode):
    local = cache(tmp_path)
    try:
        local.apply_page(page(90, 100), local.generation)
        tts = local.store_media(
            "tts", "assistant_tts", b"tts", local.generation, ".wav"
        )
        image = local.store_media("image", "image", b"image", local.generation, ".png")
        local.save_pending("pending", {"message": "尚未确认"})
        with local._db:
            local._db.execute(
                "UPDATE media SET last_used=?", (time.time() - 400 * 86400,)
            )
        preview = local.clear(mode)
        assert preview["applied"] is False and preview["media_count"] == 1
        assert image.exists() and tts.exists()
        result = local.clear(mode, apply=True)
        assert not image.exists() and tts.read_bytes() == b"tts"
        assert result["protected_tts_bytes"] == 3
        local.save_pending("pending", {"message": "尚未确认"})
        assert local.stats()["message_count"] == (0 if mode == "all" else 10)
        assert local.media_path("tts", "assistant_tts") == tts
    finally:
        local.close()


def test_late_page_is_discarded_after_clear_and_new_live_message_still_arrives(
    tmp_path,
):
    local = cache(tmp_path)
    try:
        generation = local.generation
        local.clear("all", apply=True)
        with pytest.raises(CacheInvalidated):
            local.apply_page(page(90, 100), generation)
        with pytest.raises(CacheInvalidated):
            local.store_media("late-image", "image", b"late", generation)
        assert local.stats()["media_bytes"]["image"] == 0
        assert local.stats()["message_count"] == 0
        assert local.apply_message(
            {"history_epoch": "epoch", "item": page(100, 101)["items"][0]}
        )
        assert local.stats()["message_count"] == 1
    finally:
        local.close()


def test_scope_isolation_and_epoch_replacement_keep_protected_audio(tmp_path):
    first = cache(tmp_path)
    second = LocalChatCache(tmp_path, "https://example.test", "another-user")
    try:
        first.apply_page(page(90, 100), first.generation)
        tts = first.store_media(
            "tts", "assistant_tts", b"tts", first.generation, ".wav"
        )
        assert second.stats()["message_count"] == 0
        first.apply_state(
            {"history_epoch": "replacement", "latest_index": 100}, first.generation
        )
        assert first.stats()["message_count"] == 0
        assert tts.exists()
        assert first.media_path("tts", "assistant_tts") is None
        first.apply_message(
            {
                "history_epoch": "replacement",
                "item": {
                    "uuid": "tts",
                    "index": 1,
                    "source": "agent",
                    "type": "text",
                    "content": "已验证回复",
                    "media": [],
                },
            }
        )
        assert first.media_path("tts", "assistant_tts") == tts
    finally:
        first.close()
        second.close()


def test_recently_used_old_message_media_survives_age_cleanup(tmp_path):
    local = cache(tmp_path)
    try:
        path = local.store_media("old-message", "image", b"image", local.generation)
        assert local.clear("older-1m", apply=True)["media_count"] == 0
        assert path.exists()
    finally:
        local.close()


def test_cli_cleanup_requires_explicit_apply():
    preview = parse_command("/cache clear all").actions[0]
    confirmed = parse_command("/cache clear all --apply").actions[0]
    assert preview == {
        "action": "cache.clear",
        "params": {"mode": "all", "apply": False},
    }
    assert confirmed["params"]["apply"] is True


def test_two_active_readers_keep_media_protected_until_both_finish(tmp_path):
    local = cache(tmp_path)
    try:
        path = local.store_media("playing", "user_audio", b"voice", local.generation)
        local.pin(path)
        local.pin(path)
        local.unpin(path)
        assert local.clear("media", apply=True)["skipped_count"] == 1
        assert path.exists()
        local.unpin(path)
        assert local.clear("media", apply=True)["media_count"] == 1
        assert not path.exists()
    finally:
        local.close()
