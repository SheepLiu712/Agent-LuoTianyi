"""登录后的缓存同步与按需媒体获取；网络错误交由调用者明确显示。"""

import os
import threading
from pathlib import Path

import requests

from .cache import CacheInvalidated, LocalChatCache


class CachedHistory:
    def __init__(self, network, *, root=None, character_id="luotianyi", application="cli"):
        self.network = network
        self._identity = (network.base_url, network.user_id, network.message_token)
        self.sync_error = None
        self.character_id = character_id
        self._sync_lock = threading.RLock()
        self._media_locks = {}
        state = self._request("GET", "/history/state", params={"character_id": character_id}).json()
        root = (
            root or Path(os.environ.get("LOCALAPPDATA", Path.home() / ".cache")) / "AgentLuo" / f"{application}-cache"
        )
        self.local = LocalChatCache(root, network.base_url, state["user_id"], character_id)
        self.local.apply_state(state, self.local.generation)

    def _request(self, method, path, **kwargs):
        if not self.network.user_id or not self.network.message_token:
            raise PermissionError("必须在线登录后才能读取缓存")
        if self._identity != (self.network.base_url, self.network.user_id, self.network.message_token):
            raise CacheInvalidated("登录范围已改变")
        response = self.network.session.request(
            method,
            self.network.base_url + path,
            headers={"Authorization": f"Bearer {self.network.message_token}"},
            timeout=20,
            verify=self.network.verify_ssl,
            **kwargs,
        )
        if response.status_code == 401:
            self.network.message_token = None
            raise PermissionError("认证已失效，请重新登录")
        response.raise_for_status()
        return response

    def synchronize(self):
        with self._sync_lock:
            generation = self.local.generation
            state = self._request("GET", "/history/state", params={"character_id": self.character_id}).json()
            if state["user_id"] != self.local.scope["user_id"]:
                raise CacheInvalidated("登录账号已改变")
            self.local.apply_state(state, generation)

    def page(self, count=50, through=None, *, check_state=True):
        if type(count) is not int or not 1 <= count <= 200:
            raise ValueError("每页数量必须为 1～200")
        self.sync_error = None
        try:
            return self._page(count, through, check_state=check_state)
        except (requests.ConnectionError, requests.Timeout) as error:
            self.sync_error = str(error)
            generation = self.local.generation
            items, _ = self.local.page(count, through)
            return items, items[0]["index"] - 1 if items else 0, generation

    def _page(self, count, through, *, check_state):
        with self._sync_lock:
            if check_state:
                self.synchronize()
            generation = self.local.generation
            while True:
                items, gap = self.local.page(count, through)
                if gap is None:
                    self.local.check_generation(generation)
                    return items, items[0]["index"] - 1 if items else 0, generation
                page = self._request(
                    "GET",
                    "/history",
                    params={
                        "protocol_version": 2,
                        "character_id": self.character_id,
                        "history_epoch": self.local.epoch,
                        "after_index": gap[0],
                        "through_index": gap[1],
                        "limit": min(count, 50),
                        "direction": "desc",
                    },
                ).json()
                self.local.apply_page(page, generation)

    def status(self, items):
        candidates = []
        for item in items:
            for medium in item.get("media", []):
                if self.local.media_path(item["uuid"], medium["purpose"], touch=False) is None:
                    candidates.append({"message_uuid": item["uuid"], "purpose": medium["purpose"]})
        if not candidates:
            return {}
        generation = self.local.generation
        result = self._request(
            "POST",
            "/media/status",
            json={
                "character_id": self.character_id,
                "history_epoch": self.local.epoch,
                "items": candidates,
            },
        ).json()
        if generation != self.local.generation:
            raise CacheInvalidated("媒体状态请求已失效")
        return {(row["message_uuid"], row["purpose"]): row for row in result["items"]}

    def media(self, uuid, purpose):
        generation = self.local.generation
        with self._sync_lock:
            lock = self._media_locks.setdefault((uuid, purpose), threading.Lock())
        with lock:
            self.local.check_generation(generation)
            existing = self.local.media_path(uuid, purpose, pin=True)
            if existing is not None:
                return existing
            response = self._request(
                "GET",
                f"/media/messages/{uuid}/{purpose}",
                params={
                    "character_id": self.character_id,
                    "history_epoch": self.local.epoch,
                },
            )
            mime = response.headers.get("content-type", "").split(";")[0]
            suffix = {
                "image/png": ".png",
                "image/jpeg": ".jpg",
                "image/webp": ".webp",
                "image/gif": ".gif",
                "audio/mp4": ".m4a",
            }.get(mime, ".bin")
            path = self.local.store_media(uuid, purpose, response.content, generation, suffix, pin=True)
            self.local.enforce_limit()
            return path

    def clear(self, mode, *, apply=False):
        result = self.local.clear(mode, apply=apply)
        if apply:
            # requests 的在途阻塞读取不能安全强制中断；先使结果失效，再等待旧操作退出。
            with self._sync_lock:
                locks = tuple(self._media_locks.values())
            for lock in locks:
                with lock:
                    pass
        return result
