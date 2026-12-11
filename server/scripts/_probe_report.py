"""供离线采样入口共用的样本校验、统计及报告格式。"""

import hashlib
import json
from datetime import datetime, timezone
from math import isfinite
from pathlib import Path

SCHEMA_VERSION = 1
CASE_DIRECTORY = Path(__file__).with_name("probe_cases")


def digest(value) -> str:
    data = json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"), allow_nan=False)
    return hashlib.sha256(data.encode("utf-8")).hexdigest()


def read_cases(path: Path) -> tuple[int, list[dict]]:
    data = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(data, dict) or type(data.get("schema_version")) is not int:
        raise ValueError("样本文件必须提供整数 schema_version")
    if data["schema_version"] != SCHEMA_VERSION:
        raise ValueError(f"不支持的样本版本 {data['schema_version']}")
    cases = data.get("cases")
    if not isinstance(cases, list) or not cases:
        raise ValueError("样本文件必须提供非空 cases 列表")
    seen = set()
    for case in cases:
        if not isinstance(case, dict) or not isinstance(case.get("id"), str) or not case["id"].strip():
            raise ValueError("每个样本必须有非空字符串 id")
        if case["id"] in seen:
            raise ValueError(f"样本 ID 重复 {case['id']}")
        if not isinstance(case.get("input"), dict) or "expected" not in case:
            raise ValueError(f"样本 {case['id']} 必须包含 input 对象和 expected")
        seen.add(case["id"])
    return data["schema_version"], cases


def latency_ms(values) -> dict:
    ordered = sorted(value for value in values if value is not None)
    count = len(ordered)

    def percentile(fraction):
        if not ordered:
            return None
        position = (count - 1) * fraction
        lower = int(position)
        return round(ordered[lower] + (ordered[min(lower + 1, count - 1)] - ordered[lower]) * (position - lower), 3)

    return {
        "unit": "ms",
        "count": count,
        "algorithm": "linear_interpolation_n_minus_1",
        "p50": percentile(0.5),
        "p95": percentile(0.95),
    }


def new_report(probe: str, cases_version: int, repeat: int, units: dict, public_config: dict, **metadata) -> dict:
    return {
        "schema_version": SCHEMA_VERSION,
        "probe": probe,
        "run": {
            "time_utc": datetime.now(timezone.utc).isoformat(),
            "cases_version": cases_version,
            "repeat": repeat,
            "units": units,
            "config": public_config,
            **metadata,
        },
        "cases": [],
        "summary": {},
    }


def write_report(path: Path, report: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(report, ensure_ascii=False, indent=2, allow_nan=False) + "\n", encoding="utf-8")


def _rows(cases):
    return {(row["id"], row["repeat"]): row for row in cases}


def _values(current, baseline, fields):
    return {
        key: {"baseline": baseline[key], "current": current[key]}
        for key in fields
        if key in current and key in baseline
    }


def compare_reports(report: dict, baseline: dict, *, fields: tuple[str, ...], legacy: bool = False) -> dict:
    if baseline.get("schema_version") != SCHEMA_VERSION or baseline.get("probe") != report["probe"]:
        return {"status": "incompatible", "reason": "探针名称或报告版本不同"}
    current_run, baseline_run = report["run"], baseline.get("run")
    if not isinstance(baseline_run, dict) or "units" not in baseline_run:
        return {"status": "incompatible", "reason": "基线缺少运行配置或计量单位"}
    if not legacy and current_run["units"] != baseline_run["units"]:
        return {"status": "incompatible", "reason": "计量单位不同"}
    current = _rows(report["cases"])
    try:
        prior = _rows(baseline["cases"])
    except (KeyError, TypeError):
        return {"status": "incompatible", "reason": "基线样本缺少有效 ID 或重复序号"}
    if len(prior) != len(baseline["cases"]) or any("input_sha256" not in row for row in prior.values()):
        return {"status": "incompatible", "reason": "基线样本包含重复标识或缺少输入摘要"}
    matched, changed = [], []
    for key in sorted(current.keys() & prior.keys()):
        identity = {"id": key[0], "repeat": key[1]}
        row, old = current[key], prior[key]
        if row["input_sha256"] != old["input_sha256"]:
            changed.append(identity)
            continue
        matched.append({**identity, "values": _values(row, old, fields)})
        if not legacy:
            matched[-1]["expected_changed"] = row.get("expected") != old.get("expected")
    return {
        "status": "matched" if matched else "no_common_cases",
        "scope": "wants_singing_only" if legacy else "aligned_cases",
        "library_changed": current_run.get("library_sha256") != baseline_run.get("library_sha256"),
        "config_changed": (
            None if legacy else any(current_run.get(key) != baseline_run.get(key) for key in ("config", "character_id"))
        ),
        "missing_from_current": sorted(prior.keys() - current.keys()),
        "missing_from_baseline": sorted(current.keys() - prior.keys()),
        "input_changed": changed,
        "matched": matched,
    }


def read_baseline(path: Path) -> dict:
    data = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(data, dict) or not isinstance(data.get("cases"), list):
        raise ValueError("基线必须为包含 cases 列表的 JSON 报告")
    return data


def validate_sampling(repeat: int, *prices: float | None) -> None:
    if repeat < 1:
        raise ValueError("--repeat 必须为正整数")
    if any(value is not None and (not isfinite(value) or value < 0) for value in prices):
        raise ValueError("每百万 token 单价必须为非负有限数")
