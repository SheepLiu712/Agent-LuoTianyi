"""已登录范围内的消息、覆盖区间和媒体缓存；TTS 不参与清理。"""

from __future__ import annotations

import calendar
import hashlib
import json
import os
import re
import sqlite3
import threading
import time
from datetime import datetime
from pathlib import Path


class CacheInvalidated(RuntimeError):
    """请求所属的缓存范围或清理代次已经失效。"""


class LocalChatCache:
    LIMITS = (256, 512, 1024, 2048)

    def __init__(self, root, server, user_id, character_id="luotianyi"):
        self.scope = {
            "server": server.rstrip("/"),
            "user_id": user_id,
            "character_id": character_id,
        }
        digest = hashlib.sha256(json.dumps(self.scope, sort_keys=True).encode()).hexdigest()
        self.root = Path(root).resolve() / digest
        self.root.mkdir(parents=True, exist_ok=True)
        (self.root / "media").mkdir(exist_ok=True)
        self._lock = threading.RLock()
        self._generation = 0
        self._closed = False
        self._db = sqlite3.connect(self.root / "cache.db", check_same_thread=False)
        self._db.row_factory = sqlite3.Row
        self._db.executescript("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS messages (uuid TEXT PRIMARY KEY, idx INTEGER UNIQUE NOT NULL, body TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS coverage (lo INTEGER NOT NULL, hi INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS media (
                uuid TEXT NOT NULL, purpose TEXT NOT NULL, epoch TEXT NOT NULL, path TEXT NOT NULL,
                last_used REAL NOT NULL, PRIMARY KEY(uuid, purpose, epoch));
            CREATE TABLE IF NOT EXISTS pending (
                request_id TEXT PRIMARY KEY, epoch TEXT NOT NULL, body TEXT NOT NULL, receipt TEXT);
            INSERT OR IGNORE INTO settings VALUES ('limit_mib', '512');
            INSERT OR IGNORE INTO settings VALUES ('latest_index', '0');
        """)
        self._db.commit()
        self._pinned = {}

    def _setting(self, key, default=None):
        row = self._db.execute("SELECT value FROM settings WHERE key=?", (key,)).fetchone()
        return row[0] if row else default

    def _set(self, key, value):
        self._db.execute("INSERT OR REPLACE INTO settings VALUES (?,?)", (key, str(value)))

    @property
    def epoch(self):
        with self._lock:
            return self._setting("epoch")

    @property
    def generation(self):
        with self._lock:
            return self._generation

    def _check(self, generation=None):
        if self._closed or (generation is not None and generation != self._generation):
            raise CacheInvalidated("缓存已关闭或请求已因清理失效")

    def check_generation(self, generation):
        with self._lock:
            self._check(generation)

    def apply_state(self, state, generation):
        with self._lock, self._db:
            self._check(generation)
            previous = self._setting("epoch")
            if previous != state["history_epoch"]:
                self._db.execute("DELETE FROM messages")
                self._db.execute("DELETE FROM coverage")
                self._set("epoch", state["history_epoch"])
                self._set("latest_index", state["latest_index"])
                self._generation += 1
            else:
                self._set(
                    "latest_index",
                    max(int(self._setting("latest_index", "0")), state["latest_index"]),
                )
            return self._generation

    def _put(self, item):
        existing = self._db.execute("SELECT uuid FROM messages WHERE idx=?", (item["index"],)).fetchone()
        if existing and existing[0] != item["uuid"]:
            raise ValueError("同一消息序号对应不同身份")
        previous = self._db.execute("SELECT idx FROM messages WHERE uuid=?", (item["uuid"],)).fetchone()
        if previous and previous[0] != item["index"]:
            raise ValueError("已缓存消息的序号发生变化")
        self._db.execute(
            "INSERT OR REPLACE INTO messages VALUES (?,?,?)",
            (
                item["uuid"],
                item["index"],
                json.dumps(item, ensure_ascii=False),
            ),
        )

    def _cover(self, lo, hi):
        ranges = [(row[0], row[1]) for row in self._db.execute("SELECT lo,hi FROM coverage")]
        ranges.append((lo, hi))
        merged = []
        for left, right in sorted(ranges):
            if merged and left <= merged[-1][1]:
                merged[-1] = (merged[-1][0], max(right, merged[-1][1]))
            else:
                merged.append((left, right))
        self._db.execute("DELETE FROM coverage")
        self._db.executemany("INSERT INTO coverage VALUES (?,?)", merged)

    def apply_page(self, page, generation):
        with self._lock, self._db:
            self._check(generation)
            if self.epoch != page["history_epoch"]:
                raise CacheInvalidated("历史版本已改变")
            for item in page["items"]:
                self._put(item)
            bounds = page["covered_range"]
            self._cover(bounds["after_index"], bounds["through_index"])

    def apply_message(self, event):
        with self._lock, self._db:
            self._check()
            if event["history_epoch"] != self.epoch:
                return False
            item = event["item"]
            self._put(item)
            self._cover(item["index"] - 1, item["index"])
            self._set("latest_index", max(int(self._setting("latest_index")), item["index"]))
            return True

    def page(self, count=50, through=None):
        """返回缓存条目与最高的未覆盖区间；缺口不能当成已知空历史。"""
        with self._lock:
            self._check()
            through = int(self._setting("latest_index")) if through is None else through
            rows = self._db.execute(
                "SELECT body FROM messages WHERE idx<=? ORDER BY idx DESC LIMIT ?",
                (through, count),
            ).fetchall()
            items = [json.loads(row[0]) for row in rows]
            lo = items[-1]["index"] - 1 if len(items) == count else 0
            cursor = lo
            gaps = []
            for left, right in self._db.execute(
                "SELECT lo,hi FROM coverage WHERE hi>? AND lo<? ORDER BY lo",
                (lo, through),
            ):
                if left > cursor:
                    gaps.append((cursor, min(left, through)))
                cursor = max(cursor, right)
            if cursor < through:
                gaps.append((cursor, through))
            return list(reversed(items)), gaps[-1] if gaps else None

    def save_pending(self, request_id, body):
        with self._lock, self._db:
            self._check()
            previous = self._db.execute("SELECT epoch,body FROM pending WHERE request_id=?", (request_id,)).fetchone()
            encoded = json.dumps(body, sort_keys=True, ensure_ascii=False)

            def semantic_body(value):
                value = json.loads(value)
                if value.get("type") == "user_image":
                    value["payload"].pop("image_client_path", None)
                return value

            if previous and (previous[0] != self.epoch or semantic_body(previous[1]) != semantic_body(encoded)):
                raise ValueError("发送请求标识已用于不同内容或历史版本")
            self._db.execute(
                "INSERT OR IGNORE INTO pending VALUES (?,?,?,NULL)",
                (request_id, self.epoch, encoded),
            )

    def acknowledge(self, request_id, receipt):
        with self._lock, self._db:
            self._check()
            self._db.execute(
                "UPDATE pending SET receipt=? WHERE request_id=?",
                (json.dumps(receipt), request_id),
            )

    def _path(self, relative):
        result = (self.root / relative).resolve()
        if not result.is_relative_to(self.root / "media"):
            raise ValueError("缓存文件路径越界")
        return result

    def media_path(self, uuid, purpose, *, touch=True, pin=False):
        with self._lock, self._db:
            self._check()
            row = self._db.execute(
                "SELECT path FROM media WHERE uuid=? AND purpose=? AND epoch=?",
                (uuid, purpose, self.epoch),
            ).fetchone()
            if row is None and purpose == "assistant_tts":
                verified = self._db.execute("SELECT body FROM messages WHERE uuid=?", (uuid,)).fetchone()
                if verified is not None and json.loads(verified[0])["source"] != "user":
                    row = self._db.execute(
                        "SELECT path FROM media WHERE uuid=? AND purpose=? ORDER BY last_used DESC LIMIT 1",
                        (uuid, purpose),
                    ).fetchone()
            if row is None:
                return None
            path = self._path(row[0])
            if not path.is_file():
                return None
            if touch:
                self._db.execute(
                    "UPDATE media SET last_used=? WHERE uuid=? AND purpose=? AND epoch=?",
                    (time.time(), uuid, purpose, self.epoch),
                )
            if pin:
                self.pin(path)
            return path

    def import_legacy_tts(self, uuid, directory):
        """仅按已验证角色消息复制旧 TTS；与清理、换版及新文件写入互斥。"""
        with self._lock:
            self._check()
            item = self.message(uuid)
            if item is None or item["source"] != "agent" or not re.fullmatch(r"[A-Za-z0-9_-]+", uuid):
                return None
            existing = self.media_path(uuid, "assistant_tts")
            if existing is not None:
                return existing
            legacy = Path(directory) / (uuid + ".wav")
            if not legacy.is_file():
                return None
            return self.store_media(uuid, "assistant_tts", legacy.read_bytes(), self.generation, ".wav")

    def store_media(self, uuid, purpose, data, generation, suffix=".bin", *, pin=False):
        if purpose not in {"image", "user_audio", "assistant_tts"} or not data:
            raise ValueError("媒体用途或内容无效")
        if suffix not in {".bin", ".png", ".jpg", ".webp", ".gif", ".m4a", ".wav"}:
            raise ValueError("媒体扩展名无效")
        with self._lock, self._db:
            self._check(generation)
            digest = hashlib.sha256(f"{self.epoch}:{uuid}:{purpose}".encode()).hexdigest()
            relative = f"media/{digest}{suffix}"
            path = self._path(relative)
            temporary = path.with_suffix(path.suffix + ".part")
            temporary.write_bytes(data)
            os.replace(temporary, path)
            self._db.execute(
                "INSERT OR REPLACE INTO media VALUES (?,?,?,?,?)",
                (uuid, purpose, self.epoch, relative, time.time()),
            )
            if pin:
                self.pin(path)
            return path

    def pin(self, path):
        with self._lock:
            key = str(Path(path).resolve())
            self._pinned[key] = self._pinned.get(key, 0) + 1

    def unpin(self, path):
        with self._lock:
            key = str(Path(path).resolve())
            count = self._pinned.get(key, 0)
            if count <= 1:
                self._pinned.pop(key, None)
            else:
                self._pinned[key] = count - 1
        if not self._closed:
            self.enforce_limit()

    def stats(self):
        with self._lock:
            self._check()
            sizes = {"image": 0, "user_audio": 0, "assistant_tts": 0}
            for row in self._db.execute("SELECT purpose,path FROM media"):
                path = self._path(row["path"])
                if path.is_file():
                    sizes[row["purpose"]] += path.stat().st_size
            database_bytes = sum(path.stat().st_size for path in self.root.glob("cache.db*") if path.is_file())
            return {
                "scope": self.scope,
                "message_count": self._db.execute("SELECT count(*) FROM messages").fetchone()[0],
                "database_bytes": database_bytes,
                "media_bytes": sizes,
                "total_bytes": database_bytes + sum(sizes.values()),
                "limit_mib": int(self._setting("limit_mib")),
                "protected_tts_bytes": sizes["assistant_tts"],
                "notice": "所有清理均保留天依 TTS 缓存及必要索引",
            }

    def set_limit(self, mib):
        if type(mib) is not int or mib not in self.LIMITS:
            raise ValueError("容量必须为 256、512、1024 或 2048 MiB")
        with self._lock, self._db:
            self._check()
            self._set("limit_mib", mib)
        self.enforce_limit()
        return self.stats()

    def _candidates(self, cutoff=None):
        candidates, skipped = [], 0
        for row in self._db.execute("SELECT * FROM media WHERE purpose!='assistant_tts' ORDER BY last_used"):
            if cutoff is not None and row["last_used"] >= cutoff:
                continue
            path = self._path(row["path"])
            if str(path) in self._pinned:
                skipped += 1
                continue
            candidates.append((row, path, path.stat().st_size if path.is_file() else 0))
        return candidates, skipped

    def _remove(self, entries):
        for row, path, _ in entries:
            path.unlink(missing_ok=True)
            self._db.execute(
                "DELETE FROM media WHERE uuid=? AND purpose=? AND epoch=?",
                (row["uuid"], row["purpose"], row["epoch"]),
            )

    def enforce_limit(self):
        with self._lock, self._db:
            self._check()
            sizes = self.stats()["media_bytes"]
            excess = sizes["image"] + sizes["user_audio"] - int(self._setting("limit_mib")) * 1024**2
            candidates, _ = self._candidates()
            remove = []
            for candidate in candidates:
                if excess <= 0:
                    break
                remove.append(candidate)
                excess -= candidate[2]
            self._remove(remove)

    def clear(self, mode, *, apply=False):
        if mode not in {"older-6m", "older-3m", "older-1m", "media", "all"}:
            raise ValueError("清理范围无效")
        cutoff = None
        if mode.startswith("older-"):
            now = datetime.now().astimezone()
            ordinal = now.year * 12 + now.month - 1 - int(mode[6:-1])
            year, month = ordinal // 12, ordinal % 12 + 1
            cutoff = now.replace(
                year=year,
                month=month,
                day=min(now.day, calendar.monthrange(year, month)[1]),
            ).timestamp()
        with self._lock, self._db:
            self._check()
            candidates, skipped = self._candidates(cutoff)
            result = {
                "scope": self.scope,
                "mode": mode,
                "applied": apply,
                "cutoff": cutoff,
                "media_count": len(candidates),
                "media_bytes": sum(row[2] for row in candidates),
                "skipped_count": skipped,
                "protected_tts_bytes": self.stats()["protected_tts_bytes"],
                "notice": "保留天依 TTS 缓存、登录信息、容量配置和未决发送记录；不删除服务端内容",
            }
            if apply:
                self._generation += 1
                self._remove(candidates)
                if mode == "all":
                    self._db.execute("DELETE FROM messages")
                    self._db.execute("DELETE FROM coverage")
            return result

    def message(self, uuid):
        with self._lock:
            self._check()
            row = self._db.execute("SELECT body FROM messages WHERE uuid=?", (uuid,)).fetchone()
            return json.loads(row[0]) if row else None

    def close(self):
        with self._lock:
            if not self._closed:
                self._closed = True
                self._generation += 1
                self._db.close()
