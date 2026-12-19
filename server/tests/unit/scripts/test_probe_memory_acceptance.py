import hashlib
import json
import logging
import sys
import wave
from pathlib import Path
from types import SimpleNamespace

import httpx
import pytest
import requests
from openai import OpenAI
from tokenizers import Tokenizer
from tokenizers.models import WordLevel
from tokenizers.pre_tokenizers import Whitespace

from scripts import probe_memory_acceptance as probe
from scripts._probe_report import CASE_DIRECTORY, compare_reports, digest
from src.agent.skills.cognitive.singing_planner import SingingPlanner
from src.agent.skills.contracts import SingingCatalogEntry, SkillInvocation, VerifiedSingingSegment
from src.agent.skills.expression.singing import EmptySongAudioError
from src.domain.agent import CancellationToken
from src.domain.model_call import ModelCall
from src.infrastructure.models.llm import interface as llm_api
from src.infrastructure.models.llm import module as llm_module
from src.infrastructure.models.llm.module import LLMModule
from src.infrastructure.models.llm.prompts import MessagePromptTemplate, PromptTemplate
from src.infrastructure.models.rerank.interface import BailianRerankInterface, RerankHit
from src.infrastructure.observability import ObservabilityService

SERVER = Path(__file__).resolve().parents[3]


def _args(tmp_path, command, config):
    config_path = tmp_path / "probe-config.json"
    config_path.write_text(json.dumps(config), encoding="utf-8")
    return SimpleNamespace(
        command=command,
        config=config_path,
        repeat=1,
        baseline=None,
        character_id="luotianyi",
        cases=CASE_DIRECTORY / f"{command.replace('-', '_')}.json",
        library_root=tmp_path / "library",
        output=tmp_path / "report.json",
        input_price=None,
        output_price=None,
        allow_other_model=False,
    )


@pytest.mark.asyncio
@pytest.mark.parametrize(
    "hits, ranking, rank",
    [
        ((RerankHit(1, 0.5), RerankHit(2, 0.9)), ["appointment", "defense"], 2),
        ((RerankHit(1, 0.8),), ["defense"], 1),
        ((), [], None),
        ((RerankHit(5, 0.2),), None, None),
        ((RerankHit(1, 0.8), RerankHit(1, 0.1)), None, None),
    ],
)
async def test_rerank_reports_provider_order_rank_and_invalid_indices(tmp_path, monkeypatch, hits, ranking, rank):
    args = _args(
        tmp_path,
        "rerank",
        {
            "agent_runtime": {"chat_memory": {"rerank": {"name": "production"}}},
            "llm_service": {
                "available_rerankers": {
                    "production": {
                        "endpoint": "https://example.test/rerank",
                        "api_key": "secret",
                        "model": "gte-rerank-v2",
                        "timeout_seconds": 30,
                    },
                    "unused": {},
                }
            },
        },
    )

    async def response(self, query, candidates):
        assert self.model == "gte-rerank-v2" and len(candidates) == 3
        return hits

    monkeypatch.setattr(BailianRerankInterface, "rerank", response)
    report = await probe.run(args)
    row = report["cases"][0]
    assert row["candidate_ids"] == ["slides", "defense", "appointment"]
    if ranking is None:
        assert row["error_type"] == "ValueError"
        assert report["summary"]["unexecuted"] == 1
        assert not report["summary"]["passed"]
    else:
        assert row["ranked_candidate_ids"] == ranking
        assert row["expected_first_rank"] == rank
        assert row["top_1_hit"] == (rank == 1)
        assert [hit["index"] for hit in row["hits"]] == [hit.index for hit in hits]
        assert [hit["candidate_id"] for hit in row["hits"]] == [row["candidate_ids"][hit.index] for hit in hits]


@pytest.mark.asyncio
@pytest.mark.parametrize(
    ("response", "broken", "outcome"),
    [
        ('{"kind":"sing","song_id":"a"}', False, "correct"),
        ('{"kind":"sing","song_id":"b"}', False, "correct"),
        ('{"kind":"sing","song_id":"c"}', False, "wrong_song"),
        ('{"kind":"sing","song_id":"a"}', True, "resource_validation_failed"),
        ('{"kind":"sing","song_id":"missing"}', False, "invalid_output"),
        ('{"kind":"no_sing"}', False, "missed_sing"),
        ("not-json", False, "invalid_output"),
    ],
)
async def test_flash_scores_real_planner_resolution_and_preserves_response(response, broken, outcome):
    class Model:
        params = {"max_tokens": 256}
        prompt_template = PromptTemplate("{{ planning_context }}", ["planning_context"])
        calls = 0
        recent_response = {"content": "previous"}

        async def generate_response(self, **kwargs):
            self.calls += 1
            self.recent_response = {
                "content": response,
                "usage": {"prompt_tokens": 100, "completion_tokens": 40, "total_tokens": 140},
                "response_time_s": 0.2,
            }
            return response

    class Library:
        def catalog(self, invocation):
            return tuple(SingingCatalogEntry(song_id, song_id, "", ()) for song_id in ("a", "b", "c"))

        async def prepare_segment(self, invocation, song_id, recent):
            if broken:
                raise EmptySongAudioError(song_id)
            return VerifiedSingingSegment(song_id, "chorus", song_id, "")

    module = Model()
    config = json.loads((SERVER / "config/config.json.template").read_text(encoding="utf-8"))
    planner = SingingPlanner(
        config["agent_runtime"]["skills"]["singing_selection"],
        llm_service=SimpleNamespace(register_llm_module=lambda *args: module),
        singing=Library(),
    )
    invocation = SkillInvocation("luotianyi", ModelCall.task(), "probe", CancellationToken())
    row = {
        "input": {"message": "唱一首", "history": "", "memory_hits": []},
        "expected": {"kind": "sing", "acceptable_song_ids": ["a", "b"]},
    }
    await probe.sample_plan(planner, module, invocation, row, 1.0, 2.0)
    assert module.calls == 1
    assert row["outcome"] == outcome
    assert row["passed"] == (outcome == "correct")
    assert row["response"] == {
        "content": response,
        "usage": {"prompt_tokens": 100, "completion_tokens": 40, "total_tokens": 140},
        "response_time_s": 0.2,
        "estimated_cost_cny": 0.00018,
    }
    if "result" in row and row["result"]["kind"] == "sing":
        assert row["result"]["segment_id"] == "chorus"


def _write_song(root):
    name = "directory-secret-id"
    song = root / "songs" / name
    song.mkdir(parents=True)
    with wave.open(str(song / f"{name}.mp3"), "wb") as audio:
        audio.setnchannels(1)
        audio.setsampwidth(2)
        audio.setframerate(8000)
        audio.writeframes(b"\x01\x00" * 16000)
    (song / f"{name}.lrc").write_text("lyrics-marker", encoding="utf-8")
    (song / f"{name}.json").write_text(
        json.dumps(
            {
                "title": "展示标题",
                "description": "展示简介",
                "emotion_tags": ["温柔"],
                "segments": [{"description": "segment-marker", "start_time": 0, "end_time": 1}],
            }
        ),
        encoding="utf-8",
    )
    return song


def _run_cli(args, monkeypatch, *, exit_code=0):
    argv = [
        "probe_memory_acceptance.py",
        args.command,
        "--config",
        str(args.config),
        "--cases",
        str(args.cases),
        "--library-root",
        str(args.library_root),
        "--output",
        str(args.output),
        "--repeat",
        str(args.repeat),
    ]
    if args.input_price is not None:
        argv.extend(("--input-price", str(args.input_price), "--output-price", str(args.output_price)))
    monkeypatch.setattr(sys, "argv", argv)
    if exit_code:
        with pytest.raises(SystemExit) as exc:
            probe.main()
        assert exc.value.code == exit_code
    else:
        probe.main()


@pytest.mark.parametrize("destination", ["new_file", "metadata", "aliased_path", "hardlink", "outside"])
def test_cli_keeps_report_outside_frozen_library(tmp_path, monkeypatch, capsys, destination):
    config = json.loads((SERVER / "config/config.json.template").read_text(encoding="utf-8"))
    args = _args(tmp_path, "reply-capacity", config)
    _write_song(args.library_root)
    metadata = args.library_root / "metadata.json"
    metadata.write_text("{}", encoding="utf-8")
    sibling = tmp_path / "sibling"
    sibling.mkdir()
    paths = {
        "new_file": args.library_root / "report.json",
        "metadata": metadata,
        "aliased_path": sibling / ".." / args.library_root.name / "report.json",
        "hardlink": args.output,
        "outside": args.output,
    }
    args.output = paths[destination]
    if destination == "hardlink":
        args.output.hardlink_to(metadata)
    before = probe._library_digest(args.library_root)
    if destination == "outside":
        _run_cli(args, monkeypatch)
        assert json.loads(args.output.read_text(encoding="utf-8"))["summary"]["passed"]
    else:

        def forbidden(*args, **kwargs):
            pytest.fail("输出路径冲突时不得复制曲库")

        monkeypatch.setattr(probe.shutil, "copytree", forbidden)
        _run_cli(args, monkeypatch, exit_code=2)
        assert "--output" in capsys.readouterr().err
        assert not (args.library_root / "report.json").exists()
    assert probe._library_digest(args.library_root) == before


def _flash_args(tmp_path, backend):
    config = json.loads((SERVER / "config/config.json.template").read_text(encoding="utf-8"))
    interface = config["llm_service"]["available_llms"]["qwen3.8-flash"]
    interface.update(
        api_key="synthetic-llm-auth-key-do-not-log",
        cache_client=False,
        max_retries=1,
        request_timeout=37,
        timeout_seconds=17,
        base_url="https://sdk.example.test/v1",
        url="https://requests.example.test/v1/chat/completions",
    )
    if backend == "requests":
        interface["api_type"] = "requests"
    else:
        interface.pop("api_type")
    args = _args(tmp_path, "singing-plan", config)
    args.cases = tmp_path / "cases.json"
    args.cases.write_text(
        json.dumps(
            {
                "schema_version": 1,
                "cases": [
                    {
                        "id": "withdraw",
                        "input": {"message": "不用唱", "history": "", "memory_hits": [], "required_song_ids": []},
                        "expected": {"kind": "no_sing", "acceptable_song_ids": []},
                    }
                ],
            }
        ),
        encoding="utf-8",
    )
    _write_song(args.library_root)
    args.repeat = 2
    return args, interface["api_key"]


def _mock_flash_http(monkeypatch, backend, responses):
    received = []
    replies = iter(responses)
    if backend == "openai":

        def send(request):
            received.append(request)
            status, payload = next(replies)
            return httpx.Response(status, json=payload)

        client = httpx.Client(transport=httpx.MockTransport(send))
        monkeypatch.setattr(llm_api, "OpenAI", lambda **kwargs: OpenAI(http_client=client, **kwargs))
    else:

        def post(url, **kwargs):
            received.append((url, kwargs["headers"], kwargs["timeout"]))
            status, payload = next(replies)
            response = requests.Response()
            response.status_code = status
            response.encoding = "utf-8"
            response._content = json.dumps(payload).encode("utf-8")
            return response

        monkeypatch.setattr(llm_api.requests, "post", post)
    return received


@pytest.mark.parametrize(
    "backend,status,code,error_type",
    [
        ("openai", 401, "invalid_api_key", "AuthenticationError"),
        ("requests", 401, "invalid_api_key", "HTTPError"),
        ("openai", 400, "DataInspectionFailed", "LLMContentInspectionError"),
    ],
)
def test_cli_flash_provider_failure_stops_sampling_and_keeps_credentials_out(
    tmp_path,
    monkeypatch,
    capsys,
    caplog,
    capture_project_log,
    backend,
    status,
    code,
    error_type,
):
    args, secret = _flash_args(tmp_path, backend)
    received = _mock_flash_http(
        monkeypatch,
        backend,
        [
            (
                status,
                {
                    "error": {"code": code, "message": f"供应商回显 Authorization: Bearer {secret}"},
                    "request_id": "synthetic-request-id",
                },
            )
        ],
    )
    logger = capture_project_log(llm_api.__name__)
    capture_project_log("LLMModule:skill.singing_selection")
    console = logging.StreamHandler(sys.stdout)
    logger.addHandler(console)
    try:
        _run_cli(args, monkeypatch, exit_code=1)
    finally:
        logger.removeHandler(console)
    report_text = args.output.read_text(encoding="utf-8")
    report = json.loads(report_text)
    [row] = report["cases"]
    [request] = received
    headers = request.headers if backend == "openai" else request[1]
    assert headers["authorization"] == f"Bearer {secret}"
    assert row["status_code"] == status and row["error_type"] == error_type and row["response"] is None
    assert row["outcome"] == "provider_failure"
    summary = report["summary"]
    assert summary["unexecuted"] == 1
    assert summary["outcomes"]["provider_failure"] == 1 and summary["outcomes"]["invalid_output"] == 0
    public = report["run"]["config"]
    assert public["provider_host"] == ("sdk.example.test" if backend == "openai" else "requests.example.test")
    assert public["timeout_seconds"] == 37
    outputs = capsys.readouterr()
    for evidence in (outputs.out, caplog.text):
        assert f'"status": "{status}"' in evidence and code in evidence
    for evidence in (report_text, outputs.out, outputs.err, caplog.text):
        assert secret not in evidence and "Authorization: Bearer" not in evidence


def _completion(content, usage):
    return {
        "id": "synthetic-completion",
        "object": "chat.completion",
        "created": 1,
        "model": "qwen3.8-flash",
        "choices": [{"index": 0, "message": {"role": "assistant", "content": content}, "finish_reason": "stop"}],
        "usage": usage,
    }


@pytest.mark.parametrize("backend", ["openai", "requests"])
def test_cli_flash_http_success_with_invalid_plan_counts_invalid_output(tmp_path, monkeypatch, backend):
    args, _ = _flash_args(tmp_path, backend)
    usage = {"prompt_tokens": 100, "completion_tokens": 100, "total_tokens": 200}
    received = _mock_flash_http(monkeypatch, backend, [(200, _completion("not JSON", usage))] * args.repeat)
    _run_cli(args, monkeypatch, exit_code=1)
    report = json.loads(args.output.read_text(encoding="utf-8"))
    assert len(received) == 2
    assert report["summary"]["unexecuted"] == 0 and report["summary"]["outcomes"]["invalid_output"] == 2
    assert all(row["response"]["content"] == "not JSON" and "status_code" not in row for row in report["cases"])


@pytest.mark.parametrize("repeat", [2, 3])
def test_cli_flash_requests_prices_only_complete_token_accounting(tmp_path, monkeypatch, repeat):
    args, _ = _flash_args(tmp_path, "requests")
    args.repeat, args.input_price, args.output_price = repeat, 1, 2
    usages = [
        {"total_tokens": 200},
        {"prompt_tokens": 120, "total_tokens": 200},
        {"prompt_tokens": 120, "completion_tokens": 80, "total_tokens": 200},
    ]
    received = _mock_flash_http(
        monkeypatch, "requests", [(200, _completion('{"kind":"no_sing"}', usage)) for usage in usages]
    )
    metrics = ObservabilityService({"db_path": str(tmp_path / "metrics.sqlite")})
    monkeypatch.setattr(llm_module, "get_observability_service", lambda: metrics)
    try:
        _run_cli(args, monkeypatch)
        aggregate = metrics._query_all("SELECT COUNT(*) AS calls, SUM(total_tokens) AS tokens FROM llm_call_metrics")
        assert [(row["calls"], row["tokens"]) for row in aggregate] == [(repeat, 200 * repeat)]
    finally:
        metrics.close()
    assert len(received) == repeat
    report = json.loads(args.output.read_text(encoding="utf-8"))
    first, second, *complete = [row["response"] for row in report["cases"]]
    assert first["usage"] == {"prompt_tokens": None, "completion_tokens": None, "total_tokens": 200}
    assert second["usage"] == {**usages[1], "completion_tokens": None}
    assert first["estimated_cost_cny"] is None and second["estimated_cost_cny"] is None
    if complete:
        [third] = complete
        assert third["usage"] == usages[2]
        assert third["estimated_cost_cny"] == 0.00028
    assert report["summary"]["metered_cost_cases"] == len(complete)
    assert report["summary"]["estimated_cost_cny"] == (0.00028 if complete else None)


@pytest.mark.asyncio
async def test_capacity_uses_real_template_for_equal_and_negative_headroom_without_model_calls(tmp_path, monkeypatch):
    config = json.loads((SERVER / "config/config.json.template").read_text(encoding="utf-8"))
    runtime = config["agent_runtime"]
    settings = runtime["skills"]["reply"]
    settings = settings["profiles"][settings["active_profile"]]
    name = settings["llm_module"]["llm"]["name"]
    interface = config["llm_service"]["available_llms"][name]
    interface["api_key"] = "keep-out-of-report"
    args = _args(tmp_path, "reply-capacity", config)
    song = _write_song(args.library_root)
    originals = {path.name: path.read_bytes() for path in song.iterdir()}

    async def forbidden(*args, **kwargs):
        pytest.fail("容量探针不得生成模型回复")

    renders = []
    original_render = MessagePromptTemplate.render

    def render(template, **kwargs):
        text = original_render(template, **kwargs)
        renders.append("\n".join(m["content"] for m in text))
        return text

    monkeypatch.setattr(LLMModule, "generate_response", forbidden)
    monkeypatch.setattr(LLMModule, "generate_rendered", forbidden)
    monkeypatch.setattr(MessagePromptTemplate, "render", render)
    first = await probe.run(args)
    assert len(renders) == 4
    assert all("2026-12-11 12:00:00" in text for text in renders)
    assert "展示标题" in renders[1] and "展示简介" in renders[1] and "温柔" in renders[1]
    assert all(marker not in renders[1] for marker in ("directory-secret-id", "segment-marker", "lyrics-marker"))
    assert "展示标题" not in renders[0] and "展示标题" not in renders[2]
    assert "不抢注意力的伴奏" in renders[2] and "不抢注意力的伴奏" not in renders[1]
    assert {path.name: path.read_bytes() for path in song.iterdir()} == originals
    assert not (args.library_root / "metadata.json").exists()
    assert first["run"]["units"] == {"prompt": "character"}
    measured = first["cases"][0]["variants"]["combined"]["measured"]
    assert first["cases"][0]["variants"]["combined"]["increment_from_base"] > 0
    settings["reply_output_reserve"] = 1
    settings["reply_prompt_limit"] = measured + 100
    settings["model_context_window"] = measured + 16
    module_settings = settings["llm_module"]
    module_settings["llm"]["params"] = {"max_tokens": 16}
    args.config.write_text(json.dumps(config), encoding="utf-8")
    equal = await probe.run(args)
    reading = equal["cases"][0]["variants"]["combined"]
    assert reading["measured"] == reading["effective_limit"] == measured and reading["headroom"] == 0
    assert reading["output_reserve"] == 16 and equal["summary"]["passed"]
    settings["model_context_window"] -= 1
    args.config.write_text(json.dumps(config), encoding="utf-8")
    over = await probe.run(args)
    assert over["cases"][0]["variants"]["combined"]["headroom"] == -1
    assert not over["summary"]["passed"]
    assert "keep-out-of-report" not in json.dumps(over)


@pytest.mark.asyncio
async def test_missing_required_library_stops_before_model_assembly(tmp_path, monkeypatch):
    config = json.loads((SERVER / "config/config.json.template").read_text(encoding="utf-8"))
    args = _args(tmp_path, "singing-plan", config)
    _write_song(args.library_root)
    monkeypatch.setattr(probe, "_llm_service", lambda *args, **kwargs: pytest.fail("曲库缺项时不得装配模型"))
    with pytest.raises(ValueError, match="named-song.*普通Disco"):
        await probe.run(args)


def test_capacity_counter_uses_tokenizer_file_without_truncation_or_padding(tmp_path):
    path = tmp_path / "tokenizer.json"
    tokenizer = Tokenizer(WordLevel({"[UNK]": 0, "[PAD]": 1, "洛天依": 2}, unk_token="[UNK]"))
    tokenizer.pre_tokenizer = Whitespace()
    tokenizer.enable_truncation(max_length=1)
    tokenizer.enable_padding(length=6, pad_id=1)
    tokenizer.save(str(path))
    counter, units = probe._counter({"agent_runtime": {"chat_memory": {"reply_tokenizer_file": str(path)}}})
    assert counter("洛天依 洛天依") == 2
    assert units == {
        "prompt": "local_tokenizer_token",
        "tokenizer_sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
    }


@pytest.mark.parametrize(
    ("usage", "input_price", "output_price"),
    [
        (None, 1, 2),
        ({"prompt_tokens": 10, "completion_tokens": 5}, None, 2),
        ({"prompt_tokens": 10, "completion_tokens": 5}, 1, None),
    ],
)
def test_flash_cost_is_unknown_with_missing_price_or_usage(usage, input_price, output_price):
    evidence = probe._response_evidence({"content": "{}", "usage": usage}, input_price, output_price)
    assert evidence["estimated_cost_cny"] is None


def test_comparison_identifies_unit_input_and_environment_changes():
    baseline = {
        "probe": "reply-capacity",
        "schema_version": 1,
        "run": {"units": {"prompt": "character"}, "config": {"model": "a"}, "library_sha256": "old"},
        "cases": [
            {"id": "shared", "repeat": 1, "input_sha256": digest("x"), "combined_headroom": 5},
            {"id": "changed", "repeat": 1, "input_sha256": digest("x")},
            {"id": "missing", "repeat": 1, "input_sha256": digest("x")},
        ],
    }
    current = {
        **baseline,
        "run": {"units": {"prompt": "character"}, "config": {"model": "b"}, "library_sha256": "new"},
        "cases": [
            {"id": "changed", "repeat": 1, "input_sha256": digest("y")},
            {"id": "shared", "repeat": 1, "input_sha256": digest("x"), "combined_headroom": -5},
        ],
    }
    compared = compare_reports(current, baseline, fields=("combined_headroom",))
    assert compared["matched"][0]["values"]["combined_headroom"] == {"baseline": 5, "current": -5}
    assert compared["input_changed"] == [{"id": "changed", "repeat": 1}]
    assert compared["missing_from_current"] == [("missing", 1)]
    assert compared["library_changed"] and compared["config_changed"]
    current["run"]["units"] = {"prompt": "local_tokenizer_token"}
    incompatible = compare_reports(current, baseline, fields=("combined_headroom",))
    assert incompatible == {"status": "incompatible", "reason": "计量单位不同"}


def test_library_digest_uses_posix_string_path_order(tmp_path):
    files = [("Z.json", b"first"), ("a.json", b"second")]
    for name, content in reversed(files):
        (tmp_path / name).write_bytes(content)
    assert probe._library_digest(tmp_path) == digest([(name, hashlib.sha256(body).hexdigest()) for name, body in files])
