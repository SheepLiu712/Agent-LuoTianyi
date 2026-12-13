"""验证离线复制、实例锁及目标保护。"""

import fcntl
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch


class CopyMemoryIndexTest(unittest.TestCase):
    def test_offline_copy_keeps_source_and_refuses_active_or_existing_target(self):
        scripts = Path(__file__).resolve().parents[3] / "scripts/deploy/release"
        with patch.object(sys, "path", [str(scripts), *sys.path]):
            import copy_memory_index as copier
            from deployment_state import DeploymentError

        with tempfile.TemporaryDirectory() as temp, patch.object(copier, "verify_writers"):
            root = Path(temp).resolve() / "service"
            source = root / "data/database/chat_memory_index"
            (source / "chroma").mkdir(parents=True)
            (root / "config").mkdir()
            (root / ".runtime").mkdir()
            config = {"agent_runtime": {"chat_memory": {"index_directory": "data/database/chat_memory_index"}}}
            (root / "config/config.json").write_text(json.dumps(config), encoding="utf-8")
            files = ["index.json", "memory.sqlite", "chroma/chroma.sqlite3", "migration.verified", "memory.sqlite-wal"]
            for name in files:
                (source / name).write_bytes(name.encode())
            target = root.parent / "ssd"
            instance = {"root": str(root)}
            with (root / ".runtime/server.lock").open("w") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                with self.assertRaisesRegex(DeploymentError, "写入锁"):
                    copier.copy_index(instance, target)
                self.assertFalse(target.exists())
            self.assertEqual(copier.copy_index(instance, target), len(files))
            for name in files:
                self.assertEqual((target / name).read_bytes(), (source / name).read_bytes())
            (target / "memory.sqlite").write_bytes(b"new")
            with self.assertRaisesRegex(ValueError, "目标"):
                copier.copy_index(instance, target)
            self.assertEqual((target / "memory.sqlite").read_bytes(), b"new")
