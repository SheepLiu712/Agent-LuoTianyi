"""桌面网络层的缓存适配：独立作用域、发送回执与按需历史。"""

import threading
from pathlib import Path
from .cached_history import CachedHistory


class CachedItems(list):
    def __init__(self, items, validate, release):
        super().__init__(items)
        self.validate = validate
        self.release = release


class CachedNetworkMixin:
    def initialize_cache(self, item_factory):
        self._cache = None
        self._cache_lock = threading.RLock()
        self._cache_item_factory = item_factory
        self.ws_transport.history_listener = self._on_history_event
        self.ws_transport.prepare_message = self._prepare_message
        self.ws_transport.confirm_message = self._confirm_message

    def _prepare_message(self, event):
        if event.event_type.value not in {"user_text", "user_image", "user_voice"}:
            return
        if not self.ws_transport.wait_for_history_ready(20):
            raise TimeoutError("聊天尚未就绪")
        cache = self._ensure_cache().local
        event.payload["history_epoch"] = cache.epoch
        cache.save_pending(event.client_msg_id, {"type": event.event_type.value, "payload": event.payload})

    def _confirm_message(self, event, result):
        if result.get("ok") and result.get("message_uuid") and self._cache is not None:
            cache = self._cache.local
            cache.acknowledge(event.client_msg_id, result)
            source = event.payload.get("image_client_path")
            if event.event_type.value == "user_image" and source and Path(source).is_file():
                cache.store_media(result["message_uuid"], "image", Path(source).read_bytes(), cache.generation)
                cache.enforce_limit()

    def _ensure_cache(self):
        if not self.user_id or not self.message_token:
            raise PermissionError("必须在线登录后才能读取缓存")
        with self._cache_lock:
            if self._cache is None:
                self._cache = CachedHistory(self, application="desktop")
            return self._cache

    def close_cache(self):
        with self._cache_lock:
            self.user_id = None
            self.message_token = None
            if self._cache is not None:
                self._cache.local.close()
                self._cache = None

    def _on_history_event(self, event_type, payload):
        if not self.user_id or not self.message_token:
            return
        cache = self._ensure_cache()
        if event_type == "message.committed" and cache.local.apply_message(payload):
            return
        previous = cache.local.epoch
        cache.synchronize()
        if previous != cache.local.epoch and getattr(self, "cache_reset_listener", None):
            self.cache_reset_listener()

    def cache_action(self, action, **params):
        cache = self._ensure_cache().local
        if action == "stats":
            return cache.stats()
        if action == "limit":
            return cache.set_limit(params["mib"])
        if action == "clear":
            return self._ensure_cache().clear(params["mode"], apply=params.get("apply", False))
        raise ValueError("未知缓存操作")

    def get_cached_history(self, count=50, end_index=-1):
        if self._cache is None and not self.ws_transport.wait_for_history_ready(20):
            raise TimeoutError("会话尚未就绪，请重试")
        cache = self._ensure_cache()
        rows, boundary, generation = cache.page(count, None if end_index == -1 else end_index)
        if cache.sync_error:
            self.ws_transport._emit_system_message("历史同步失败，正在显示已有缓存；请手动重试：" + cache.sync_error)
            statuses = {}
        else:
            statuses = cache.status(rows)
        items = []
        pinned = []
        try:
            for row in rows:
                item = self._cache_item_factory(row)
                for medium in row.get("media", []):
                    purpose = medium["purpose"]
                    local = cache.local.media_path(row["uuid"], purpose, touch=False)
                    state = statuses.get((row["uuid"], purpose), medium)
                    if purpose == "image" and (local is not None or (not cache.sync_error and state.get("available"))):
                        path = cache.media(row["uuid"], purpose)
                        item.content = str(path)
                        pinned.append(path)
                    elif purpose == "user_audio":
                        item.duration_ms = state.get("duration_ms", medium.get("duration_ms", 0))
                        item.audio_available = local is not None or (
                            not cache.sync_error and state.get("available") is True
                        )
                items.append(item)
            cache.local.check_generation(generation)
        except BaseException:
            for path in pinned:
                cache.local.unpin(path)
            raise

        def release():
            while pinned:
                cache.local.unpin(pinned.pop())

        return CachedItems(items, lambda: cache.local.check_generation(generation), release), boundary

    def cached_user_audio(self, message_uuid):
        return self._ensure_cache().media(message_uuid, "user_audio")

    def save_cached_tts(self, message_uuid, audio):
        cache = self._ensure_cache().local
        return str(cache.store_media(message_uuid, "assistant_tts", audio, cache.generation, ".wav"))

    def cached_reply(self, message_uuid):
        cache = self._ensure_cache().local
        item = cache.message(message_uuid)
        if item is None or item["source"] == "user":
            return None
        path = cache.media_path(message_uuid, "assistant_tts")
        if path is None:
            path = cache.import_legacy_tts(message_uuid, Path.cwd() / "temp" / "tts_output")
        return item, path
