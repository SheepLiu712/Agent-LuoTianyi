"""在停服时复制并校验整个记忆目录。挂载切换由运维人员执行。"""

import argparse
import json
import os
import shutil
import tempfile
from pathlib import Path

from apply import deployment_lock
from cli import file_digest
from deployment_state import load_instance
from offline_steps import runtime_lock, verify_writers


def _source(root: Path) -> Path:
    config = json.loads((root / "config/config.json").read_text(encoding="utf-8"))
    source = root / "data/database/chat_memory_index"
    if config["agent_runtime"]["chat_memory"]["index_directory"] != "data/database/chat_memory_index":
        raise ValueError("只支持实例默认记忆目录")
    if source.resolve(strict=True) != source or not source.is_dir():
        raise ValueError("源目录不得经过符号链接")
    for name in ("index.json", "memory.sqlite", "chroma/chroma.sqlite3"):
        if not (source / name).is_file():
            raise ValueError(f"记忆目录缺少 {name}")
    for item in source.rglob("*"):
        if item.is_symlink() or not (item.is_file() or item.is_dir()):
            raise ValueError("记忆目录中存在链接或特殊文件")
    return source


def _copy_verified(source: Path, staging: Path) -> int:
    shutil.copytree(source, staging)
    staging.chmod(0o700)
    files = [p.relative_to(source) for p in source.rglob("*") if p.is_file()]
    for name in files:
        with (staging / name).open("rb") as stream:
            os.fsync(stream.fileno())
        if file_digest(source / name) != file_digest(staging / name):
            raise ValueError(f"副本文件摘要不一致 {name}")
    return len(files)


def copy_index(instance, target: Path):
    root = Path(instance["root"]).resolve(strict=True)
    with deployment_lock(root), runtime_lock(root):
        verify_writers(root, instance)
        source = _source(root)
        target = target.parent.resolve(strict=True) / target.name
        if target.exists() or target.is_symlink() or target.is_relative_to(root):
            raise ValueError("目标必须是实例外尚不存在的目录")
        with tempfile.TemporaryDirectory(dir=target.parent) as tmp:
            staging = Path(tmp) / "index"
            count = _copy_verified(source, staging)
            verify_writers(root, instance)
            if target.exists() or target.is_symlink():
                raise FileExistsError(target)
            staging.rename(target)
    return count


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", required=True)
    parser.add_argument("--instance", default="production")
    parser.add_argument("--target", type=Path, required=True)
    args = parser.parse_args()
    print("复制并校验文件数", copy_index(load_instance(args.config, args.instance), args.target))
