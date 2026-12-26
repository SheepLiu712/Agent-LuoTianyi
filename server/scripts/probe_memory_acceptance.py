"""对生产重排、选歌规划和回复提示容量进行隔离采样。"""

import argparse
import asyncio
import hashlib
import json
import shutil
import sys
import time
from dataclasses import asdict, replace
from os.path import samestat
from pathlib import Path
from tempfile import TemporaryDirectory
from urllib.parse import urlsplit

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
from scripts._probe_keys import evaluation_config, require_probe_key
from src.agent.context.models import UserContextSnapshot, UserProfile
from src.agent.skills.cognitive.reply import ReplySkill
from src.agent.skills.cognitive.singing_planner import SingingPlanner
from src.agent.skills.contracts import SkillInvocation
from src.agent.skills.expression.singing import EmptySongAudioError, SingingSkill
from src.agent_runtime.character_registry import CharacterRegistry
from src.agent_runtime.chat_memory import _reply_counter
from src.domain.agent import CancellationToken
from src.domain.model_call import ModelCall
from src.infrastructure.config.skills import SkillsConfig
from src.infrastructure.models.llm.errors import provider_status_code
from src.infrastructure.models.service import LLMService
from src.utils.helpers import apply_env_variables
from src.utils.server_paths import ServerPaths, resolve_server_path

PLAN_KINDS = {"sing", "no_sing", "no_match", "clarify", "request_learning"}
PUBLIC_MODEL_PARAMS = ("max_tokens", "max_completion_tokens", "temperature", "top_p", "top_k", "seed")


class ProbeOutputPathError(ValueError):
    """报告路径与冻结曲库重叠。"""


def _nonblank(value):
    return isinstance(value, str) and bool(value.strip())


def _strings(values):
    return isinstance(values, list) and all(map(_nonblank, values))


def _validate_rerank(inputs, expected):
    candidates = inputs.get("candidates")
    if set(inputs) != {"query", "candidates"} or not _nonblank(inputs.get("query")) or not candidates:
        raise ValueError("需要 query 和非空 candidates")
    if not isinstance(candidates, list):
        raise ValueError("candidates 必须为列表")
    ids = []
    for candidate in candidates:
        if (
            not isinstance(candidate, dict)
            or set(candidate) != {"id", "text"}
            or not all(map(_nonblank, candidate.values()))
        ):
            raise ValueError("候选需要非空 id 和 text")
        ids.append(candidate["id"])
    if len(ids) != len(set(ids)) or not _strings(expected) or not expected or set(expected) - set(ids):
        raise ValueError("候选 ID 必须唯一，预期 ID 必须来自候选列表")


def _validate_plan(inputs, expected):
    if not isinstance(expected, dict) or expected.get("kind") not in PLAN_KINDS:
        raise ValueError("需要合法的预期 kind")
    if set(expected) - {"kind", "acceptable_song_ids", "song_name", "candidate_song_ids"}:
        raise ValueError("选歌预期含未定义的字段")
    required, accepted = inputs.get("required_song_ids"), expected.get("acceptable_song_ids")
    if not _strings(required) or not _strings(accepted) or set(accepted) - set(required):
        raise ValueError("需要明确 required_song_ids，且 acceptable_song_ids 必须是其子集")
    if bool(accepted) != (expected["kind"] == "sing"):
        raise ValueError("预期演唱时必须指定可接受歌曲 ID，其余情况应使用空列表")
    if expected["kind"] == "request_learning" and not _nonblank(expected.get("song_name")):
        raise ValueError("需要预期学歌名")
    if expected["kind"] == "clarify":
        candidate_ids = expected.get("candidate_song_ids")
        if not _strings(candidate_ids) or set(candidate_ids) - set(required):
            raise ValueError("需要预期澄清候选，且候选必须来自 required_song_ids")
    recent = inputs.get("recent_sung_segments", [])
    if not isinstance(recent, list) or any(not _strings(pair) or len(pair) != 2 for pair in recent):
        raise ValueError("近期唱段必须由歌曲 ID 和唱段 ID 组成")


def _validate_prompt(inputs):
    if not _nonblank(inputs.get("message")) or not isinstance(inputs.get("history"), str):
        raise ValueError("需要非空 message 和字符串 history")
    if not _strings(inputs.get("memory_hits")):
        raise ValueError("需要 memory_hits 字符串列表")


def _validate_reply(inputs, expected):
    if not isinstance(inputs.get("profile"), str) or type(expected) is not bool:
        raise ValueError("需要字符串 profile 和布尔型容量预期")
    time.strptime(inputs.get("render_time", ""), "%Y-%m-%d %H:%M:%S")


def _validate_cases(command, cases):
    validate = {"rerank": _validate_rerank, "singing-plan": _validate_plan, "reply-capacity": _validate_reply}[command]
    for case in cases:
        try:
            if command != "rerank":
                extra = (
                    {"required_song_ids", "recent_sung_segments"}
                    if command == "singing-plan"
                    else {"profile", "render_time"}
                )
                inputs = case["input"]
                if set(inputs) - ({"message", "history", "memory_hits"} | extra):
                    raise ValueError("样本输入含未定义的字段")
                _validate_prompt(inputs)
            validate(case["input"], case["expected"])
        except (TypeError, ValueError) as error:
            raise ValueError(f"样本 {case['id']}：{error}") from error


def _sample_row(case, repeat):
    return {
        "id": case["id"],
        "repeat": repeat,
        "input": case["input"],
        "input_sha256": digest(case["input"]),
        "expected": case["expected"],
    }


def _model_run_config(name, interface):
    endpoint = urlsplit(interface.get("endpoint") or interface.get("url") or interface.get("base_url") or "")
    return {
        "interface": name,
        "model": interface["model"],
        "provider_host": endpoint.hostname,
        "timeout_seconds": interface.get("request_timeout", interface.get("timeout_seconds")),
        "api_type": interface.get("api_type"),
    }


def _failure(error):
    result = {"error_type": type(error).__name__}
    if (status := provider_status_code(error)) is not None:
        result["status_code"] = status
    return result


async def sample_rerank(module, row):
    inputs = row["input"]
    candidates = inputs["candidates"]
    ids = [candidate["id"] for candidate in candidates]
    row["candidate_ids"] = ids
    started = time.perf_counter()
    try:
        hits = await module.rerank(inputs["query"], tuple(candidate["text"] for candidate in candidates))
    finally:
        row["elapsed_ms"] = round((time.perf_counter() - started) * 1000, 3)
    ordered = sorted(hits, key=lambda hit: hit.score, reverse=True)
    rank = next((index for index, hit in enumerate(ordered, 1) if ids[hit.index] in row["expected"]), None)
    row.update(
        hits=[{**asdict(hit), "candidate_id": ids[hit.index]} for hit in hits],
        ranked_candidate_ids=[ids[hit.index] for hit in ordered],
        expected_first_rank=rank,
        top_1_hit=rank == 1,
        passed=rank == 1,
    )


def _require_songs(cases, catalog):
    ids = {song.song_id for song in catalog}
    missing = {}
    for case in cases:
        required = set(case["input"]["required_song_ids"])
        if absent := required - ids:
            missing[case["id"]] = sorted(absent)
    if missing:
        raise ValueError(f"冻结曲库缺少样本所需可唱目录 ID：{json.dumps(missing, ensure_ascii=False)}")


def _resolution_details(resolution):
    return {
        "kind": resolution.kind,
        "song_id": resolution.segment.song_id if resolution.segment else None,
        "segment_id": resolution.segment.segment_id if resolution.segment else None,
        "song_name": resolution.song_name,
        "already_wished": resolution.already_wished,
        "clarification_candidates": [asdict(candidate) for candidate in resolution.candidates],
    }


def _plan_outcome(expected, result):
    want_sing, did_sing = expected["kind"] == "sing", result["kind"] == "sing"
    if did_sing and not want_sing:
        return "false_sing"
    if want_sing and not did_sing:
        return "missed_sing"
    if did_sing and result["song_id"] not in expected["acceptable_song_ids"]:
        return "wrong_song"
    if result["kind"] != expected["kind"] or ("song_name" in expected and expected["song_name"] != result["song_name"]):
        return "unexpected_resolution"
    if "candidate_song_ids" in expected:
        candidates = {candidate["song_id"] for candidate in result["clarification_candidates"]}
        if candidates != set(expected["candidate_song_ids"]):
            return "unexpected_resolution"
    return "correct"


def _response_evidence(response, input_price, output_price):
    usage = response.get("usage") or {}
    input_tokens, output_tokens = usage.get("prompt_tokens"), usage.get("completion_tokens")
    cost = None
    if None not in (input_tokens, output_tokens, input_price, output_price):
        cost = (input_tokens * input_price + output_tokens * output_price) / 1_000_000
    return {
        "content": response.get("content"),
        "usage": {key: usage.get(key) for key in ("prompt_tokens", "completion_tokens", "total_tokens")},
        "response_time_s": response.get("response_time_s"),
        "estimated_cost_cny": cost,
    }


async def sample_plan(planner, module, invocation, row, input_price, output_price):
    inputs = row["input"]
    previous = module.recent_response
    started = time.perf_counter()
    try:
        resolution = await planner.plan(
            invocation,
            single_attempt=True,
            reply_topic=inputs["message"],
            conversation_history=inputs["history"],
            memory_hits=inputs["memory_hits"],
            recent_sung_segments=tuple(tuple(pair) for pair in inputs.get("recent_sung_segments", [])),
        )
    except EmptySongAudioError as error:
        row.update(outcome="resource_validation_failed", **_failure(error))
    except (TypeError, ValueError, OSError) as error:
        if module.recent_response is previous:
            raise
        row.update(
            outcome="resource_validation_failed" if isinstance(error, OSError) else "invalid_output", **_failure(error)
        )
    else:
        result = _resolution_details(resolution)
        row.update(result=result, outcome=_plan_outcome(row["expected"], result))
    finally:
        response = module.recent_response
        row["response"] = _response_evidence(response, input_price, output_price) if response is not previous else None
        row["elapsed_ms"] = round((time.perf_counter() - started) * 1000, 3)
    row["passed"] = row["outcome"] == "correct"


def sample_capacity(reply, character_id, catalog, row):
    inputs = row["input"]
    user = UserContextSnapshot(profile=UserProfile(description=inputs["profile"]))
    display = tuple(song.display() for song in catalog)
    readings = {
        label: asdict(
            reply.measure_prompt_capacity(
                character_id,
                reply_topic=inputs["message"],
                user_context=user,
                conversation_history=inputs["history"],
                current_time=inputs["render_time"],
                memory_hits=inputs["memory_hits"] if with_memory else None,
                singing_context=display if with_catalog else None,
            )
        )
        for label, with_catalog, with_memory in (
            ("base", False, False),
            ("catalog", True, False),
            ("memory", False, True),
            ("combined", True, True),
        )
    }
    base = readings["base"]["measured"]
    for reading in readings.values():
        increment = reading["measured"] - base
        limit = reading["effective_limit"]
        reading.update(
            increment_from_base=increment,
            share_of_limit=reading["measured"] / limit if limit > 0 else None,
            increment_share_of_limit=increment / limit if limit > 0 else None,
        )
    within_limit = all(reading["headroom"] >= 0 for reading in readings.values())
    row.update(
        variants=readings,
        within_limit=within_limit,
        passed=within_limit == row["expected"],
        combined_headroom=readings["combined"]["headroom"],
    )


def _llm_service(config, module_config, *, offline=False):
    name = module_config["llm"]["name"]
    llm = config["llm_service"]
    interface = llm["available_llms"][name]
    if not offline:
        require_probe_key(interface)
    selected = {**interface, "api_key": "offline-capacity-probe"} if offline else interface
    prompt_manager = {
        "template_dir": str(resolve_server_path(llm["prompt_manager"]["template_dir"])),
    }
    service = LLMService({"available_llms": {name: selected}, "prompt_manager": prompt_manager})
    info = service.llm_interfaces[name].get_interface_info()
    return service, _model_run_config(name, {**info, "api_type": interface.get("api_type", "openai")})


def _counter(config):
    options = config["agent_runtime"]["chat_memory"]
    path = options.get("reply_tokenizer_file")
    if path is None:
        return _reply_counter(options), {"prompt": "character"}
    checksum = hashlib.sha256(resolve_server_path(path).read_bytes()).hexdigest()
    return _reply_counter(options), {"prompt": "local_tokenizer_token", "tokenizer_sha256": checksum}


def _library_source(args, config):
    settings = config["agent_runtime"]["skills"]["singing"]["characters"][args.character_id]
    source = args.library_root or resolve_server_path(settings["resource_path"])
    if not (source / "songs").is_dir():
        raise ValueError(f"曲库根目录必须包含 songs 子目录：{source}")
    return source, settings


def _validate_output_path(output: Path, source: Path) -> None:
    output, source = output.resolve(), source.resolve()
    if output.is_relative_to(source):
        raise ProbeOutputPathError("--output 必须位于冻结曲库之外")
    if output.is_file():
        info = output.stat()
        if info.st_nlink > 1 and any(samestat(info, path.stat()) for path in source.rglob("*") if path.is_file()):
            raise ProbeOutputPathError("--output 与冻结曲库中的文件指向同一文件")


def _library_digest(source):
    files = (path for path in source.rglob("*") if path.is_file())
    with_digests = []
    for path in sorted(files, key=lambda path: path.relative_to(source).as_posix()):
        with path.open("rb") as handle:
            checksum = hashlib.sha256()
            while chunk := handle.read(1024 * 1024):
                checksum.update(chunk)
        with_digests.append((path.relative_to(source).as_posix(), checksum.hexdigest()))
    return digest(with_digests)


def _module_config(config, character_id, module):
    skills = config["agent_runtime"]["skills"]
    if module == "singing-plan":
        return SkillsConfig.require_singing_selection(skills["singing_selection"])
    reply = skills["reply"]
    merged = {**reply, **reply.get("characters", {}).get(character_id, {})}
    return SkillsConfig.resolve_reply_profile(merged)["llm_module"]


async def _run_singing_plan(args, config, cases, version, singing, invocation, catalog, library_sha):
    _require_songs(cases, catalog)
    count, units = _counter(config)
    settings = config["agent_runtime"]["skills"]["singing_selection"]
    module_config = _module_config(config, args.character_id, args.command)
    service, public = _llm_service(config, module_config)
    if public["model"] != "qwen3.8-flash" and not args.allow_other_model:
        raise ValueError(f"选歌验收要求 qwen3.8-flash，实际配置模型 {public['model']}，可显式使用 --allow-other-model")
    planner = SingingPlanner(settings, llm_service=service, singing=singing, count_tokens=count)
    module = service.llm_modules["skill.singing_selection"]
    public.update(
        template_sha256=digest(module.prompt_template.template_str),
        model_context_window=settings["model_context_window"],
        output_reserve=settings["output_reserve"],
        input_price_cny_per_million=args.input_price,
        output_price_cny_per_million=args.output_price,
        model_params={key: module.params[key] for key in PUBLIC_MODEL_PARAMS if key in module.params},
        enable_thinking=module.enable_thinking,
        use_json=module.use_json,
        stream=module.stream,
    )
    report = new_report(
        args.command,
        version,
        args.repeat,
        {**units, "latency": "ms", "cost": "CNY", "usage": "provider_token"},
        public,
        library_sha256=library_sha,
        character_id=args.character_id,
    )

    async def sample(row):
        await sample_plan(planner, module, invocation, row, args.input_price, args.output_price)

    await _collect(report, cases, args.repeat, sample)
    rows = report["cases"]
    report["summary"]["outcomes"] = {
        outcome: sum(row.get("outcome") == outcome for row in rows)
        for outcome in (
            "correct",
            "false_sing",
            "missed_sing",
            "wrong_song",
            "invalid_output",
            "provider_failure",
            "resource_validation_failed",
            "unexpected_resolution",
        )
    }
    responses = [row["response"] for row in rows if row.get("response") is not None]
    report["summary"]["response_latency"] = latency_ms(
        response["response_time_s"] * 1000 for response in responses if response["response_time_s"] is not None
    )
    costs = [response["estimated_cost_cny"] for response in responses if response["estimated_cost_cny"] is not None]
    report["summary"].update(metered_cost_cases=len(costs), estimated_cost_cny=sum(costs) if costs else None)
    return report


async def _run_reply_capacity(args, config, cases, version, catalog, library_sha):
    count, units = _counter(config)
    runtime = config["agent_runtime"]
    module_config = _module_config(config, args.character_id, args.command)
    service, public = _llm_service(config, module_config, offline=True)
    registry = CharacterRegistry(runtime.get("character_registry", {}))
    registry.resolve_targets((args.character_id,))
    profile = registry.get(args.character_id)
    profile_files = {
        key: str(resolve_server_path(value))
        for key in ("static_variables_file", "llm_tone_mapping_file")
        if (value := getattr(profile, key))
    }
    reply = ReplySkill(
        runtime["skills"]["reply"],
        llm_service=service,
        characters={args.character_id: replace(profile, **profile_files)},
        count_tokens=count,
    )
    module = service.llm_modules[f"skill.reply.generate.{args.character_id}"]
    public.update(
        template_sha256=digest(
            module.prompt_template.messages
            if hasattr(module.prompt_template, "messages")
            else module.prompt_template.template_str
        ),
        persona_sha256=hashlib.sha256(Path(profile_files["static_variables_file"]).read_bytes()).hexdigest(),
    )
    report = new_report(
        args.command, version, args.repeat, units, public, library_sha256=library_sha, character_id=args.character_id
    )

    async def sample(row):
        sample_capacity(reply, args.character_id, catalog, row)

    await _collect(report, cases, args.repeat, sample)
    if report["cases"] and (variants := report["cases"][0].get("variants")):
        capacity = variants["base"]
        public.update({key: capacity[key] for key in ("effective_limit", "model_context_window", "output_reserve")})
    report["summary"]["over_limit_cases"] = sum(row.get("within_limit") is False for row in report["cases"])
    return report


async def _run_catalog_probe(args, config, cases, version):
    source, settings = _library_source(args, config)
    _validate_output_path(args.output, source)
    with TemporaryDirectory(prefix="agentluo-probe-") as directory:
        library = Path(directory) / "library"
        shutil.copytree(source, library)
        library_sha = _library_digest(library)
        singing = SingingSkill({"characters": {args.character_id: {**settings, "resource_path": str(library)}}})
        invocation = SkillInvocation(
            args.character_id, ModelCall.task(), "memory-acceptance-probe", CancellationToken()
        )
        catalog = singing.catalog(invocation)
        if args.command == "singing-plan":
            return await _run_singing_plan(args, config, cases, version, singing, invocation, catalog, library_sha)
        return await _run_reply_capacity(args, config, cases, version, catalog, library_sha)


async def _run_rerank(args, config, cases, version):
    settings = config["agent_runtime"]["chat_memory"]
    name = settings["rerank"]["name"]
    interface = config["llm_service"]["available_rerankers"][name]
    require_probe_key(interface)
    service = LLMService({"available_rerankers": {name: interface}})
    module = service.register_rerank_module("memory-acceptance-probe", settings)
    report = new_report(
        args.command, version, args.repeat, {"latency": "ms", "rank": "position"}, _model_run_config(name, interface)
    )

    async def sample(row):
        await sample_rerank(module, row)

    await _collect(report, cases, args.repeat, sample)
    successful = [row for row in report["cases"] if "hits" in row]
    report["summary"].update(
        top_1_hits=sum(row["top_1_hit"] for row in successful),
        ranked_cases=len(successful),
        empty_results=sum(not row["hits"] for row in successful),
        partial_results=sum(0 < len(row["hits"]) < len(row["candidate_ids"]) for row in successful),
    )
    return report


async def _collect(report, cases, repeat, sample):
    rows = report["cases"]
    stopped = False
    for index in range(1, repeat + 1):
        for case in cases:
            row = _sample_row(case, index)
            rows.append(row)
            try:
                await sample(row)
            except Exception as error:
                row.update(passed=False, **_failure(error))
                if "status_code" in row:
                    row["outcome"] = "provider_failure"
                stopped = True
                break
        if stopped:
            break
    planned = repeat * len(cases)
    report["summary"] = {
        "planned": planned,
        "unexecuted": planned - len(rows),
        "passed": len(rows) == planned and all(row["passed"] for row in rows),
    }
    if report["probe"] != "reply-capacity":
        report["summary"]["local_latency"] = latency_ms(row.get("elapsed_ms") for row in rows)


async def run(args):
    validate_sampling(args.repeat, getattr(args, "input_price", None), getattr(args, "output_price", None))
    version, cases = read_cases(args.cases)
    _validate_cases(args.command, cases)
    baseline = read_baseline(args.baseline) if args.baseline else None
    config = ServerPaths.from_environment().resolve_config(
        apply_env_variables(
            evaluation_config(
                json.loads(args.config.read_text(encoding="utf-8")), offline=args.command == "reply-capacity"
            )
        )
    )
    execute = _run_rerank if args.command == "rerank" else _run_catalog_probe
    report = await execute(args, config, cases, version)
    if baseline is not None:
        fields = {
            "rerank": ("expected_first_rank", "top_1_hit", "elapsed_ms"),
            "singing-plan": ("outcome", "elapsed_ms"),
            "reply-capacity": ("combined_headroom", "within_limit"),
        }[args.command]
        report["comparison"] = compare_reports(report, baseline, fields=fields)
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    subcommands = parser.add_subparsers(dest="command", required=True)
    for command in ("rerank", "singing-plan", "reply-capacity"):
        sub = subcommands.add_parser(command)
        sub.add_argument("--config", type=Path, default=resolve_server_path("config/config.json"))
        sub.add_argument("--cases", type=Path, default=CASE_DIRECTORY / f"{command.replace('-', '_')}.json")
        sub.add_argument("--repeat", type=int, default=1)
        sub.add_argument("--baseline", type=Path)
        sub.add_argument("--output", type=Path, required=True)
        if command != "rerank":
            sub.add_argument("--character-id", default="luotianyi")
            sub.add_argument("--library-root", type=Path, help="包含 songs 子目录的冻结曲库根目录")
        if command == "singing-plan":
            sub.add_argument("--allow-other-model", action="store_true")
            sub.add_argument("--input-price", type=float, help="每百万输入 token 的人民币单价")
            sub.add_argument("--output-price", type=float, help="每百万输出 token 的人民币单价")
    args = parser.parse_args()
    args.output = args.output.resolve()
    try:
        report = asyncio.run(run(args))
    except ProbeOutputPathError as error:
        parser.error(str(error))
    write_report(args.output, report)
    print(json.dumps({"passed": report["summary"]["passed"], "cases": len(report["cases"])}))
    if not report["summary"]["passed"]:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
