"""在隔离目录用真实嵌入验证 #483；write/search 分别运行证明进程间持久化。"""

import argparse
import asyncio
import json
import os
import sys
import time
from dataclasses import asdict
from datetime import datetime, timezone
from pathlib import Path

from sqlalchemy import create_engine

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from scripts._probe_keys import evaluation_key
from src.agent.memory import Memory, MemorySearchConfig
from src.agent.memory.contracts import MemoryAccess, MemoryInput, MemoryQuery, MemorySourceRef, TextMemoryMaterial
from src.infrastructure.models.service import LLMService
from src.infrastructure.persistence.memory.chroma_index import ChromaMemoryIndex, IndexConfig, initialize_index
from src.infrastructure.persistence.memory.schema import initialize_schema
from src.infrastructure.persistence.memory.store import MemoryStore

FACTS = [
    ("allergy", "我一吃花生就会出现严重的过敏反应。"),
    ("code", "项目代号 ZXQ904，周五下午三点进行答辩。"),
    ("travel", "上个月我去了青岛旅行，最喜欢海边的日落。"),
    ("food", "我喜欢吃番茄炒鸡蛋，喜欢甜味。"),
]
PROBES = [("我需要避开什么坚果以免身体不适？", "allergy"), ("ZXQ904", "code")]


async def run(args) -> dict:
    """本脚本只验证固定语料召回，不代表整体聊天质量或最终预算验收。"""
    config = IndexConfig("text-embedding-v4", 1024, "memory-v1-probe")
    engine = create_engine(f"sqlite:///{(args.directory / 'memory.sqlite').resolve().as_posix()}")
    if args.phase == "write":
        initialize_schema(engine)
        initialize_index(args.directory / "index", config)
    service = LLMService(
        {
            "available_embeddings": {
                "probe": {
                    "model": config.embedding_model,
                    "api_key": evaluation_key(),
                    "base_url": "https://dashscope.aliyuncs.com/compatible-mode/v1",
                    "max_attempts": 1,
                }
            }
        }
    )
    module = service.register_embedding_module("MemoryProbe", {"embedding": {"name": "probe"}})
    store = MemoryStore(
        engine=engine, embeddings=module, vector_index=ChromaMemoryIndex(args.directory / "index", config)
    )
    memory = Memory(
        store=store,
        character_ids=frozenset({"luotianyi"}),
        search_config=MemorySearchConfig(count_tokens=len, max_returned_tokens=100000),
    )
    access = MemoryAccess("luotianyi", "probe-user")
    now = datetime(2026, 12, 5, tzinfo=timezone.utc)
    report = {
        "phase": args.phase,
        "model": module.model,
        "pid": os.getpid(),
        "token_counter": "本探针使用字符计数和宽容量；模型分词预算由调用方配置",
        "results": [],
    }
    try:
        if args.phase == "write":
            for key, text in FACTS:
                ref = MemorySourceRef("accepted_fact", key)
                value = MemoryInput(
                    "accepted_fact",
                    ref,
                    "luotianyi",
                    "probe-user",
                    "user_character_private",
                    now,
                    (TextMemoryMaterial(ref, None, None, text, now, None),),
                    None,
                    None,
                )
                result = await memory.write(access, value)
                report["results"].append({"source": key, **asdict(result)})
        else:
            snapshot = await store.snapshot()
            identities = {o["id"]: o["source_record_id"] for o in snapshot.objects}
            for text, expected in PROBES:
                started = time.perf_counter()
                result = await memory.search(
                    access, MemoryQuery(text, now, "Asia/Shanghai", ("user",)), max_candidates=2, association="none"
                )
                actual = [identities[i.object.ref.node_id] for i in result.items]
                vector, keyword = await store.recall(text, {c["id"] for c in snapshot.chunks}, 4, 4)
                row = {
                    "query": text,
                    "expected": expected,
                    "actual": actual,
                    "passed": expected in actual,
                    "elapsed_ms": round((time.perf_counter() - started) * 1000, 2),
                    "candidates": asdict(result),
                    "vector_hits": [asdict(h) for h in vector],
                    "keyword_hits": [asdict(h) for h in keyword],
                }
                report["results"].append(row)
    finally:
        engine.dispose()
    return report


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--directory", type=Path, required=True)
    parser.add_argument("--phase", choices=("write", "search"), required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    args.directory.mkdir(parents=True, exist_ok=True)
    report = asyncio.run(run(args))
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(
        json.dumps(report, ensure_ascii=False, indent=2, default=lambda d: d.isoformat()), encoding="utf-8"
    )
    if args.phase == "search" and not all(r["passed"] for r in report["results"]):
        raise SystemExit("真实召回探针未全部通过，详见结果文件")
    print(f"{args.phase}: {len(report['results'])} 项完成")


if __name__ == "__main__":
    main()
