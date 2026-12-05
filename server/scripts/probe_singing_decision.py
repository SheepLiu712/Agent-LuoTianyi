"""使用 QWEN_API_KEY 运行 #489 的真实演唱请求识别样例并保留逐例证据。"""

import argparse
import asyncio
import json
import logging
import math
import os
import sys
import time
from dataclasses import asdict
from datetime import datetime, timezone
from pathlib import Path

import httpx

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from src.agent.skills.cognitive.singing_decision import SingingDecisionSkill
from src.infrastructure.models.service import LLMService
from src.utils.logger import get_logger

CASES = [
    ("指定歌曲", "请唱一首《普通DISCO》", "", True),
    ("指定情感", "给我唱一首开心的歌吧", "", True),
    ("随机点歌", "随便唱首歌给我听", "", True),
    ("讨论歌曲", "这首歌的编曲挺有意思，我们聊聊它", "", False),
    ("能力询问", "你会唱《普通DISCO》吗？", "", False),
    ("明确拒绝", "今天不要唱歌了，陪我聊会天", "", False),
    ("历史点歌", "我们来讨论明天的答辩", "用户：唱首歌。天依：刚才已经唱完了。", False),
    ("历史取消", "不用唱了", "用户：唱一首开心的歌。天依：好。", False),
    ("指代请求", "那就唱这首吧", "用户：你知道普通DISCO吗？天依：知道。", True),
    ("引用他人", "朋友昨天对你说‘唱首歌’，那时你怎么回答的？", "", False),
]


class MetricsCapture(logging.Handler):
    """读取模块已有计量事件；不改变生产调用接口。"""

    def __init__(self) -> None:
        super().__init__()
        self.events: list[dict] = []

    def emit(self, record: logging.LogRecord) -> None:
        if hasattr(record, "decision_metrics"):
            self.events.append(record.decision_metrics)


async def run(args) -> dict:
    service = LLMService(
        {
            "available_decision_models": {
                "singing": {
                    "endpoint": args.endpoint,
                    "api_key": os.environ["QWEN_API_KEY"],
                    "model": "decision-model",
                    "timeout_seconds": 30,
                }
            }
        }
    )
    module = service.register_decision_module("SingingDecisionProbe", {"decision": {"name": "singing"}})
    skill = SingingDecisionSkill(module)
    capture = MetricsCapture()
    logger = get_logger("src.infrastructure.models.decision.module")
    logger.addHandler(capture)
    report = {
        "time_utc": datetime.now(timezone.utc).isoformat(),
        "model": "decision-model",
        "endpoint": args.endpoint,
        "input_price_cny_per_million": args.input_price,
        "price_source": "https://help.aliyun.com/zh/model-studio/decision-model-stable",
        "cost_note": "按输入量与指定单价估算，不是账单结算；失败请求费用未知。",
        "cases": [],
    }
    try:
        for name, message, history, expected in CASES:
            started = time.perf_counter()
            row = {"name": name, "message": message, "history": history, "expected": expected}
            try:
                result = await skill.decide(message, conversation_history=history)
                metrics = capture.events[-1]
                row.update(
                    {
                        "result": asdict(result),
                        "metrics": metrics,
                        "passed": result.wants_singing == expected,
                        "estimated_cost_cny": metrics["input_tokens"] * args.input_price / 1000000,
                    }
                )
            except Exception as exc:
                row.update({"error_type": type(exc).__name__, "passed": False, "estimated_cost_cny": None})
                if isinstance(exc, httpx.HTTPStatusError):
                    row["http_status"] = exc.response.status_code
                row["elapsed_ms"] = round((time.perf_counter() - started) * 1000, 3)
                report["cases"].append(row)
                report["remaining_cases"] = len(CASES) - len(report["cases"])
                break  # 认证或协议错误不重复计费探测，不伪造后续结果。
            row["elapsed_ms"] = round((time.perf_counter() - started) * 1000, 3)
            report["cases"].append(row)
    finally:
        logger.removeHandler(capture)
    report["passed"] = len(report["cases"]) == len(CASES) and all(r["passed"] for r in report["cases"])
    report["estimated_success_cost_cny"] = sum(r["estimated_cost_cny"] or 0 for r in report["cases"])
    return report


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--endpoint", default=os.environ.get("BAILIAN_DECISION_ENDPOINT"))
    parser.add_argument("--input-price", type=float, required=True, help="所在地域每百万输入 token 的人民币单价")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if not args.endpoint or not math.isfinite(args.input_price) or args.input_price < 0:
        parser.error("必须提供决策模型完整 Endpoint 及有效单价")
    report = asyncio.run(run(args))
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
    print(json.dumps({"passed": report["passed"], "cases": len(report["cases"])}))
    if not report["passed"]:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
