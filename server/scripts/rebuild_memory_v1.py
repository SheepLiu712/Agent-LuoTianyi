"""停用记忆读写后，从 SQL 正本显式检查或重建第一版索引。"""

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
from src.infrastructure.persistence.memory.rebuild import pending_counts, rebuild_index, verify_index
from src.infrastructure.persistence.memory.schema import prepare_search_indexes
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
    action = parser.add_mutually_exclusive_group()
    action.add_argument("--pending-only", action="store_true", help="只读 SQL，报告未完成的内容和片段数")
    action.add_argument("--prepare-search", action="store_true", help="离线补建检索索引，不更改正本与向量")
    parser.add_argument("--sample-size", type=int, help="仅搭配 --verify-only，抽样核验内容并检查全库数量")
    parser.add_argument("--database", type=Path, required=True)
    parser.add_argument("--song-database", type=Path, help="歌曲正本库，默认使用实例配置的路径")
    parser.add_argument("--index", type=Path)
    parser.add_argument("--manifest", type=Path, help="目标索引 JSON 清单")
    action.add_argument("--verify-only", action="store_true", help="仅核对现有索引，不重建、不调用模型")
    parser.add_argument("--base-url", help="重建时必填的嵌入服务地址")
    parser.add_argument("--key-env", default="QWEN_API_KEY")
    parser.add_argument("--offline", action="store_true", help="确认所有记忆读写进程已停止")
    args = parser.parse_args()
    if args.sample_size is not None and (not args.verify_only or args.sample_size <= 0):
        parser.error("--sample-size 必须是正整数且只能搭配 --verify-only")
    if not args.database.is_file() or (not args.offline and not args.pending_only):
        parser.error("必须先停止记忆读写，并指定已存在的 SQL 文件")
    if args.pending_only or args.prepare_search:
        engine = create_engine(f"sqlite:///{args.database.resolve().as_posix()}")
        try:
            if args.pending_only:
                print(json.dumps({"pending": pending_counts(engine)}))
            else:
                prepare_search_indexes(engine)
                print(json.dumps({"search_indexes_ready": True}))
        finally:
            engine.dispose()
        return
    if not args.index or not args.manifest:
        parser.error("核验和重建必须指定 --index 与 --manifest")
    data = json.loads(args.manifest.read_text(encoding="utf-8"))
    config = IndexConfig(**{key: value for key, value in data.items() if key != "config_hash"})
    if args.verify_only:
        if "config_hash" in data and data["config_hash"] != config.config_hash:
            parser.error("清单配置摘要不一致")
        engine = create_engine(f"sqlite:///{args.database.resolve().as_posix()}")
        try:
            count = verify_index(
                engine=engine, directory=args.index, config=config, offline=True, sample_size=args.sample_size
            )
            print(json.dumps({"verified_contents": count}))
        finally:
            engine.dispose()
        return
    if not args.base_url:
        parser.error("重建时必须指定 --base-url")
    song_config = resolve_song_config(args.song_database)
    if not song_database_path(song_config).is_file():
        parser.error("必须指定已存在的歌曲正本库")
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
