import json
from pathlib import Path
from types import SimpleNamespace

import httpx
import pytest

from scripts import probe_singing_decision as probe
from scripts._probe_report import write_report
from src.infrastructure.models.decision.interface import BailianDecisionInterface, DecisionResponse
from src.infrastructure.models.decision.module import DecisionModule

FIXTURES = Path(__file__).resolve().parents[2] / "fixtures"


def _args(tmp_path, monkeypatch, expected, *, baseline=None):
    monkeypatch.setenv("QWEN_API_KEY", "production-key")
    monkeypatch.setenv("QWEN_EVAL_API_KEY", "do-not-write-this-key")
    monkeypatch.setenv("BAILIAN_DECISION_ENDPOINT", "https://example.test/compatible-mode/v1/systemone")
    cases = tmp_path / "cases.json"
    cases.write_text(
        json.dumps(
            {
                "schema_version": 1,
                "cases": [
                    {"id": f"case-{index}", "input": {"message": f"sample {index}", "history": ""}, "expected": label}
                    for index, label in enumerate(expected)
                ],
            }
        ),
        encoding="utf-8",
    )
    return SimpleNamespace(config=None, endpoint=None, cases=cases, repeat=1, baseline=baseline, input_price=0.5)


@pytest.mark.asyncio
async def test_four_classes_and_directional_errors_use_evaluated_denominators(tmp_path, monkeypatch):
    args = _args(tmp_path, monkeypatch, [0, 1, 2, 3, 0, 2, 1])
    choices = iter([0, 1, 2, 3, 3, 1, 0])

    async def respond(self, state, criteria):
        assert len(criteria) == 4
        choice = next(choices)
        return DecisionResponse(choice, self.model, f"req-{choice}", 200, 38.0, 45.0)

    monkeypatch.setattr(BailianDecisionInterface, "choose", respond)
    report = await probe.run(args)
    summary = report["summary"]
    assert summary["confusion_matrix"] == [[1, 0, 0, 1], [1, 1, 0, 0], [0, 1, 1, 0], [0, 0, 0, 1]]
    assert summary["dimensions"]["wants_singing"] == {
        "negative": 4,
        "positive": 3,
        "false_positive": 1,
        "false_negative": 0,
        "false_positive_rate": 0.25,
        "false_negative_rate": 0,
    }
    assert summary["dimensions"]["asks_singing_capability"] == {
        "negative": 4,
        "positive": 3,
        "false_positive": 1,
        "false_negative": 1,
        "false_positive_rate": 0.25,
        "false_negative_rate": 1 / 3,
    }
    assert summary["provider_latency"]["count"] == 7
    assert summary["provider_latency"]["p95"] == 38.0
    assert summary["provider_latency"]["algorithm"] == "linear_interpolation_n_minus_1"
    assert report["cases"][4]["result"] == {"wants_singing": True, "asks_singing_capability": True}
    assert report["cases"][4]["metrics"]["request_id"] == "req-3"
    output = tmp_path / "result.json"
    write_report(output, report)
    serialized = output.read_text(encoding="utf-8")
    assert "do-not-write-this-key" not in serialized and "Authorization" not in serialized
    assert set(json.loads(serialized)) == {"schema_version", "probe", "run", "cases", "summary"}


@pytest.mark.asyncio
@pytest.mark.parametrize("failure", ["authentication", "protocol", "no_event"])
async def test_failure_or_missing_event_cannot_reuse_previous_measurement(tmp_path, monkeypatch, failure):
    args = _args(tmp_path, monkeypatch, [0, 1, 2])

    async def respond(self, state, criteria):
        return DecisionResponse(0, self.model, "first", 22, 10.0, 12.0)

    original = DecisionModule.choose

    async def choose(self, state, choices):
        if "sample 0" in state:
            return await original(self, state, choices)
        if failure == "authentication":
            request = httpx.Request("POST", "https://example.test")
            raise httpx.HTTPStatusError(
                "provider rejected auth", request=request, response=httpx.Response(401, request=request)
            )
        if failure == "protocol":
            raise ValueError("protocol")
        return 1 if "sample 1" in state else 2

    monkeypatch.setattr(BailianDecisionInterface, "choose", respond)
    monkeypatch.setattr(DecisionModule, "choose", choose)
    report = await probe.run(args)
    first, second, *_ = report["cases"]
    assert first["metrics"]["input_tokens"] == 22
    assert second["metrics"] is None and second["estimated_cost_cny"] is None
    assert report["summary"]["provider_latency"]["count"] == 1
    if failure == "no_event":
        assert report["summary"]["passed"]
    else:
        assert report["summary"]["failed"] == 1
        assert report["summary"]["unexecuted"] == 1
        assert report["summary"]["dimensions"]["asks_singing_capability"]["positive"] == 0
        assert report["summary"]["dimensions"]["asks_singing_capability"]["false_negative_rate"] is None
        assert second.get("http_status") == (401 if failure == "authentication" else None)


@pytest.mark.asyncio
async def test_historical_binary_baseline_aligns_original_inputs_only(tmp_path, monkeypatch):
    path = FIXTURES / "decision_model" / "real_singing_decision_2026-12-06.json"
    args = _args(tmp_path, monkeypatch, [0], baseline=path)
    args.cases = probe.DEFAULT_CASES
    _, cases = probe.read_cases(args.cases)
    choices = iter(case["expected"] for case in cases)

    async def respond(self, state, criteria):
        return DecisionResponse(next(choices), self.model, "request", 10, 1.0, 2.0)

    monkeypatch.setattr(BailianDecisionInterface, "choose", respond)
    report = await probe.run(args)
    comparison = report["comparison"]
    assert comparison["scope"] == "wants_singing_only"
    assert len(comparison["matched"]) == 10
    assert comparison["missing_from_current"] == []
    assert len(comparison["missing_from_baseline"]) == 3
    assert all(set(pair["values"]) == {"wants_singing"} for pair in comparison["matched"])


@pytest.mark.asyncio
@pytest.mark.parametrize("key", ["", "production-key"])
async def test_probe_refuses_missing_or_shared_key(tmp_path, monkeypatch, key):
    args = _args(tmp_path, monkeypatch, [0])
    monkeypatch.setenv("QWEN_EVAL_API_KEY", key)
    with pytest.raises(ValueError, match="QWEN_EVAL_API_KEY"):
        await probe.run(args)


@pytest.mark.asyncio
async def test_config_selects_only_referenced_decision_interface(tmp_path, monkeypatch):
    args = _args(tmp_path, monkeypatch, [0])
    args.repeat = 2
    args.config = tmp_path / "production.json"
    args.config.write_text(
        json.dumps(
            {
                "agent_runtime": {"skills": {"singing_decision": {"decision": {"name": "selected"}}}},
                "llm_service": {
                    "available_decision_models": {
                        "unused": {"endpoint": "invalid"},
                        "selected": {
                            "endpoint": "https://configured.test/compatible-mode/v1/systemone",
                            "api_key": "$QWEN_API_KEY",
                            "model": "decision-model",
                        },
                    }
                },
            }
        ),
        encoding="utf-8",
    )

    async def respond(self, state, criteria):
        assert self.endpoint.startswith("https://configured.test/")
        assert self.api_key == "do-not-write-this-key"
        return DecisionResponse(0, self.model, "request", 10, 1.0, 2.0)

    monkeypatch.setattr(BailianDecisionInterface, "choose", respond)
    report = await probe.run(args)
    assert report["summary"]["passed"]
    assert [case["repeat"] for case in report["cases"]] == [1, 2]
    assert report["run"]["config"]["interface"] == "selected"
