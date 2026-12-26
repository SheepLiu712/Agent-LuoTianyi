"""用生产唱歌决策技能采样四类意图，保留逐例结果与供应商计量。"""

import argparse
import asyncio
import json
import logging
import os
import sys
import time
from dataclasses import asdict
from pathlib import Path
from urllib.parse import urlsplit

import httpx

SERVER = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SERVER))

from scripts._probe_report import (
    CASE_DIRECTORY,
    compare_reports,
    digest,
    latency_ms,
    new_report,
    read_baseline,
    read_cases,
    validate_sampling,
    write_report,
)
from scripts._probe_keys import evaluation_config, evaluation_key, require_probe_key
from src.agent.skills.cognitive.singing_decision import SingingDecisionSkill
from src.infrastructure.models.service import LLMService
from src.utils.helpers import apply_env_variables
from src.utils.logger import get_logger

DEFAULT_CASES = CASE_DIRECTORY / "singing_decision.json"
MODULE_NAME = "SingingDecisionProbe"
DIMENSIONS = ("wants_singing", "asks_singing_capability")
CLASSES = ((True, False), (False, False), (False, True), (True, True))
METRIC_KEYS = ("choice", "model", "request_id", "input_tokens", "provider_latency_ms")


class MetricsCapture(logging.Handler):
    """只接收当前任务内此探针模块的一次调用计量。"""

    event: dict | None = None
    task: asyncio.Task | None = None

    def emit(self, record: logging.LogRecord) -> None:
        metrics = getattr(record, "decision_metrics", {})
        if self.task is not None and metrics.get("module") == MODULE_NAME and asyncio.current_task() is self.task:
            self.event = {key: metrics[key] for key in METRIC_KEYS if key in metrics}


def _config(args):
    if args.config:
        config = apply_env_variables(evaluation_config(json.loads(args.config.read_text(encoding="utf-8"))))
        name = config["agent_runtime"]["skills"]["singing_decision"]["decision"]["name"]
        interface = config["llm_service"]["available_decision_models"][name].copy()
    else:
        name = "singing"
        interface = {"api_key": evaluation_key(), "model": "decision-model", "timeout_seconds": 30}
    require_probe_key(interface)
    endpoint = args.endpoint or (
        interface.get("endpoint") if args.config else os.environ.get("BAILIAN_DECISION_ENDPOINT")
    )
    if not endpoint or endpoint.startswith("$"):
        raise ValueError("必须配置决策模型完整 Endpoint")
    return name, {**interface, "endpoint": endpoint}


def decision_summary(rows, planned: int) -> dict:
    matrix = [[0] * 4 for _ in CLASSES]
    counts = {name: {"negative": 0, "positive": 0, "false_positive": 0, "false_negative": 0} for name in DIMENSIONS}
    completed = [row for row in rows if "result" in row]
    for row in completed:
        actual = row["actual_class"]
        expected = row["expected"]
        matrix[expected][actual] += 1
        for name, want, predicted in zip(DIMENSIONS, CLASSES[expected], CLASSES[actual], strict=True):
            stats = counts[name]
            stats["positive" if want else "negative"] += 1
            stats["false_positive"] += int(predicted and not want)
            stats["false_negative"] += int(want and not predicted)
    for stats in counts.values():
        stats["false_positive_rate"] = stats["false_positive"] / stats["negative"] if stats["negative"] else None
        stats["false_negative_rate"] = stats["false_negative"] / stats["positive"] if stats["positive"] else None
    cost = [row["estimated_cost_cny"] for row in rows if row["estimated_cost_cny"] is not None]
    return {
        "passed": len(completed) == planned and all(row["passed"] for row in completed),
        "planned": planned,
        "completed": len(completed),
        "failed": len(rows) - len(completed),
        "unexecuted": planned - len(rows),
        "correct": sum(row["passed"] for row in completed),
        "confusion_matrix": matrix,
        "class_order": [0, 1, 2, 3],
        "dimensions": counts,
        "local_latency": latency_ms(row["elapsed_ms"] for row in rows),
        "provider_latency": latency_ms((row["metrics"] or {}).get("provider_latency_ms") for row in rows),
        "metered_cost_cases": len(cost),
        "estimated_cost_cny": sum(cost) if cost else None,
    }


def _validate_cases(cases):
    for case in cases:
        inputs, expected = case["input"], case["expected"]
        if set(inputs) != {"message", "history"} or not all(isinstance(value, str) for value in inputs.values()):
            raise ValueError(f"{case['id']} 需要字符串 message 和 history")
        if not inputs["message"].strip() or type(expected) is not int or expected not in range(4):
            raise ValueError(f"{case['id']} 需要非空 message 和 0 至 3 的分类预期")


async def _sample(skill, capture, case, repeat, price):
    inputs = case["input"]
    row = {
        "id": case["id"],
        "repeat": repeat,
        "input": inputs,
        "input_sha256": digest(inputs),
        "expected": case["expected"],
        "passed": False,
    }
    capture.event = None
    capture.task = asyncio.current_task()
    start = time.perf_counter()
    try:
        result = asdict(await skill.decide(inputs["message"], conversation_history=inputs["history"]))
        actual = CLASSES.index(tuple(result[name] for name in DIMENSIONS))
        row.update(result=result, actual_class=actual, passed=actual == case["expected"], **result)
    except Exception as error:
        row["error_type"] = type(error).__name__
        if isinstance(error, httpx.HTTPStatusError):
            row["http_status"] = error.response.status_code
    finally:
        capture.task = None
    metrics = capture.event
    tokens = (metrics or {}).get("input_tokens")
    row.update(
        metrics=metrics,
        estimated_cost_cny=tokens * price / 1_000_000 if tokens is not None else None,
        elapsed_ms=round((time.perf_counter() - start) * 1000, 3),
    )
    return row


def _legacy_baseline(baseline):
    if "schema_version" in baseline or not all(
        isinstance(row, dict)
        and {"name", "message", "history", "expected"} <= row.keys()
        and type(row["expected"]) is bool
        for row in baseline["cases"]
    ):
        return None
    _, cases = read_cases(DEFAULT_CASES)
    known = {case["legacy_name"]: case["id"] for case in cases if "legacy_name" in case}
    rows = [
        {
            "id": known.get(row["name"], row["name"]),
            "repeat": 1,
            "input_sha256": digest({"message": row["message"], "history": row["history"]}),
            "wants_singing": row.get("result", {}).get("wants_singing"),
        }
        for row in baseline["cases"]
    ]
    return {"schema_version": 1, "probe": "singing-decision", "run": {"units": {}}, "cases": rows}


async def run(args) -> dict:
    validate_sampling(args.repeat, args.input_price)
    version, cases = read_cases(args.cases)
    _validate_cases(cases)
    baseline = read_baseline(args.baseline) if args.baseline else None
    name, interface = _config(args)
    service = LLMService({"available_decision_models": {name: interface}})
    skill = SingingDecisionSkill(service.register_decision_module(MODULE_NAME, {"decision": {"name": name}}))
    public = {
        "interface": name,
        "model": interface["model"],
        "timeout_seconds": interface.get("timeout_seconds", 30),
        "provider_host": urlsplit(interface["endpoint"]).hostname,
        "input_price_cny_per_million": args.input_price,
    }
    report = new_report(
        "singing-decision", version, args.repeat, {"latency": "ms", "input": "provider_token", "cost": "CNY"}, public
    )
    await _collect(report["cases"], cases, args.repeat, args.input_price, skill)
    report["summary"] = decision_summary(report["cases"], len(cases) * args.repeat)
    if baseline is not None:
        legacy = _legacy_baseline(baseline)
        fields = ("wants_singing",) if legacy else (*DIMENSIONS, "actual_class", "elapsed_ms")
        report["comparison"] = compare_reports(report, legacy or baseline, fields=fields, legacy=legacy is not None)
    return report


async def _collect(rows, cases, repeat, price, skill):
    capture = MetricsCapture()
    logger = get_logger("src.infrastructure.models.decision.module")
    level = logger.level
    logger.setLevel(min(logger.getEffectiveLevel(), logging.INFO))
    logger.addHandler(capture)
    try:
        for index in range(1, repeat + 1):
            for case in cases:
                row = await _sample(skill, capture, case, index, price)
                rows.append(row)
                if "error_type" in row:
                    return
    finally:
        logger.removeHandler(capture)
        logger.setLevel(level)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--endpoint")
    parser.add_argument("--config", type=Path)
    parser.add_argument("--cases", type=Path, default=DEFAULT_CASES)
    parser.add_argument("--repeat", type=int, default=1)
    parser.add_argument("--baseline", type=Path)
    parser.add_argument("--input-price", type=float, required=True, help="每百万输入 token 的人民币单价")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    report = asyncio.run(run(args))
    write_report(args.output, report)
    print(json.dumps({"passed": report["summary"]["passed"], "cases": len(report["cases"])}))
    if not report["summary"]["passed"]:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
