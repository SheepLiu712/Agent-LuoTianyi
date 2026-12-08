"""停用记忆读写后，从 SQL 正本显式重建第一版索引。"""

import argparse
import asyncio
import json
import os
import sys
from pathlib import Path

from sqlalchemy import create_engine

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from src.infrastructure.config.store import ConfigStore
from src.infrastructure.models.service import LLMService
from src.infrastructure.persistence.memory.chroma_index import IndexConfig
from src.infrastructure.persistence.memory.rebuild import rebuild_index
from src.infrastructure.persistence.song_knowledge import SongRows, open_song_database, song_database_path
from src.utils.server_paths import ServerPaths


def resolve_song_config(database: Path | None) -> dict:
    if database is not None:
        path = database.resolve()
        return {"db_folder": str(path.parent), "db_file": path.name}
    paths = ServerPaths.from_environment()
    config = ConfigStore(paths.config_dir / "config.json", root_dir=paths.code_root).read_resolved()
    return config["agent_runtime"]["chat_memory"]["song_database"]


def main() -> None:
    """密钥只从指定环境变量读取；命令行不接受密钥正文。"""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--database", type=Path, required=True)
    parser.add_argument("--song-database", type=Path, help="歌曲正本库，默认使用实例配置的路径")
    parser.add_argument("--index", type=Path, required=True)
    parser.add_argument("--manifest", type=Path, required=True, help="目标索引 JSON 清单")
    parser.add_argument("--base-url", required=True)
    parser.add_argument("--key-env", default="QWEN_API_KEY")
    parser.add_argument("--offline", action="store_true", help="确认所有记忆读写进程已停止")
    args = parser.parse_args()
    if not args.offline or not args.database.is_file():
        parser.error("必须先停止记忆读写，并指定已存在的 SQL 文件")
    song_config = resolve_song_config(args.song_database)
    if not song_database_path(song_config).is_file():
        parser.error("必须指定已存在的歌曲正本库")
    data = json.loads(args.manifest.read_text(encoding="utf-8"))
    data.pop("config_hash", None)
    config = IndexConfig(**data)
    service = LLMService(
        {
            "available_embeddings": {
                "rebuild": {
                    "model": config.embedding_model,
                    "base_url": args.base_url,
                    "api_key": os.environ[args.key_env],
                }
            }
        }
    )
    module = service.register_embedding_module("RebuildMemory", {"embedding": {"name": "rebuild"}})
    engine = create_engine(f"sqlite:///{args.database.resolve().as_posix()}")
    song_engine = open_song_database(song_config)
    try:
        count = asyncio.run(
            rebuild_index(
                engine=engine,
                directory=args.index,
                config=config,
                embeddings=module,
                offline=True,
                songs=SongRows(song_engine),
            )
        )
        print(json.dumps({"rebuilt_contents": count}))
    finally:
        song_engine.dispose()
        engine.dispose()


if __name__ == "__main__":
    main()
