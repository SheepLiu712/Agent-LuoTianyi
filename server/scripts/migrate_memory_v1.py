"""在停写快照上预检、构建和核对第一版记忆。"""

import argparse
import asyncio
import json
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from src.application.memory_migration import MigrationSources, build, preflight, verify
from src.application.memory_migration.sources import read_index_config
from src.infrastructure.models.service import LLMService


def arguments():
    parser = argparse.ArgumentParser(
        description=__doc__,
        epilog=(
            "三个子命令使用同一组源参数和目标清单。仅 build 需要嵌入模型凭据。"
            "目标目录包含 business.sqlite、songs.sqlite、memory.sqlite、index.json 和 chroma/。"
        ),
    )
    commands = parser.add_subparsers(dest="command", required=True)
    for action in ("preflight", "build", "verify"):
        entry = commands.add_parser(action)
        entry.add_argument("--database", type=Path, required=True, help="源业务 SQLite")
        entry.add_argument("--song-database", type=Path, required=True, help="源歌曲 SQLite")
        entry.add_argument("--memory-database", type=Path, help="已有新版 memory.sqlite")
        entry.add_argument("--legacy-index", type=Path, help="旧向量索引目录")
        entry.add_argument("--legacy-collection", default="luotianyi_memory")
        entry.add_argument("--source-index", type=Path, help="已有新版索引目录，登记位置和清单")
        entry.add_argument("--config", type=Path, help="盘点旧配置键的实例配置 JSON")
        entry.add_argument(
            "--mapping",
            type=Path,
            help=(
                "人工证据 JSON。songs 按原 UUID 给出 source、external_song_id、evidence。"
                "dynamics 和 legacy_character_memory_ids 按记录 ID 给出 character_id、evidence。"
            ),
        )
        entry.add_argument("--citywalk", type=Path, help="包含原始漫步报告的 JSON 文件或目录")
        entry.add_argument("--character-id", help="未接纳歌曲、独立漫步报告及无角色标识的历史漫步向量的已核实角色")
        entry.add_argument("--manifest", type=Path, required=True, help="目标索引配置 JSON")
        entry.add_argument("--work", type=Path, required=True, help="审计报告的独立目录")
        if action != "preflight":
            entry.add_argument("--target", type=Path, required=True, help="隔离目标目录")
        if action == "build":
            entry.add_argument("--offline", action="store_true", help="确认相关读写已停止")
            entry.add_argument("--base-url", required=True)
            entry.add_argument("--key-env", default="QWEN_API_KEY")
    return parser.parse_args()


def embedding(args, config):
    service = LLMService(
        {
            "available_embeddings": {
                "migration": {
                    "model": config.embedding_model,
                    "base_url": args.base_url,
                    "api_key": os.environ[args.key_env],
                }
            }
        }
    )
    return service.register_embedding_module("MigrateMemory", {"embedding": {"name": "migration"}})


def main():
    args = arguments()
    sources = MigrationSources(
        args.database,
        args.song_database,
        args.memory_database,
        args.legacy_index,
        args.source_index,
        args.config,
        args.mapping,
        args.citywalk,
        args.legacy_collection,
    )
    config = read_index_config(args.manifest)
    options = {"character_id": args.character_id}
    if args.command == "preflight":
        result = preflight(sources, config, args.work, **options)
    elif args.command == "build":
        result = asyncio.run(
            build(
                sources,
                config,
                args.work,
                args.target,
                embedding(args, config),
                offline=args.offline,
                **options,
            )
        )
    else:
        result = verify(sources, config, args.work, args.target, **options)
    print(json.dumps(result, ensure_ascii=False))
    return 0 if result.get("can_build", True) else 1


if __name__ == "__main__":
    raise SystemExit(main())
