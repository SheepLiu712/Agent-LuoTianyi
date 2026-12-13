#!/usr/bin/env python3
"""Offline checks for the Godot mobile chat client.

Runs a headless import (catches parse/import errors), the GDScript test suite,
the loopback live integration against ``scripts/mock_chat_server.py`` and the
``contracts/chat_v1`` pytest suite. Exits non-zero on any failure so the CI job
cannot mistake a crashed Godot process or a hidden ``SCRIPT ERROR`` for a pass.

Exit codes: 0 = passed, 1 = check failed, 2 = usage or environment error.
Usage: ``python client-godot-mobile/scripts/check.py --godot <executable>``.
Set ``GODOT_BIN`` to omit ``--godot``.
"""

from __future__ import annotations

import argparse
import os
import subprocess
import sys
from pathlib import Path

PROJECT_DIR = Path(__file__).resolve().parent.parent
REPO_ROOT = PROJECT_DIR.parent
TEST_SCRIPT = "res://tests/test_runner.gd"
LIVE_TESTS_FILE = PROJECT_DIR / "tests" / "integration" / "test_live_mock.py"
CONTRACTS_TESTS_DIR = REPO_ROOT / "contracts" / "chat_v1" / "tests"
IMPORT_TIMEOUT_SECONDS = 300
TEST_TIMEOUT_SECONDS = 300
INTEGRATION_TIMEOUT_SECONDS = 300
CONTRACTS_TIMEOUT_SECONDS = 180


class CheckError(RuntimeError):
    """A check could not run or reported a failure."""


def run_godot(
    godot: Path,
    arguments: list[str],
    timeout: int,
    environment: dict[str, str] | None = None,
) -> subprocess.CompletedProcess[str]:
    try:
        completed = subprocess.run(
            [str(godot), *arguments],
            cwd=PROJECT_DIR,
            env=environment,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=timeout,
            check=False,
        )
    except subprocess.TimeoutExpired as exc:
        raise CheckError(f"Godot timed out after {timeout}s: {' '.join(arguments)}") from exc
    except OSError as exc:
        raise CheckError(f"Failed to start Godot: {exc}") from exc
    return completed


def emit_output(completed: subprocess.CompletedProcess[str]) -> None:
    if completed.stdout:
        print(completed.stdout, end="" if completed.stdout.endswith("\n") else "\n")
    if completed.stderr:
        print(completed.stderr, end="" if completed.stderr.endswith("\n") else "\n", file=sys.stderr)


def check_import(godot: Path) -> None:
    completed = run_godot(godot, ["--headless", "--path", str(PROJECT_DIR), "--import"], IMPORT_TIMEOUT_SECONDS)
    if completed.returncode != 0:
        emit_output(completed)
        raise CheckError(f"Headless import failed with exit code {completed.returncode}")
    output = (completed.stdout or "") + (completed.stderr or "")
    lowered = output.lower()
    if "script error" in lowered or "parse error" in lowered or "failed to load" in lowered:
        emit_output(completed)
        raise CheckError("Headless import reported script errors")


def check_tests(godot: Path) -> None:
    completed = run_godot(
        godot,
        ["--headless", "--path", str(PROJECT_DIR), "--script", TEST_SCRIPT],
        TEST_TIMEOUT_SECONDS,
    )
    if completed.returncode != 0:
        emit_output(completed)
        raise CheckError(f"GDScript suite failed with exit code {completed.returncode}")
    output = (completed.stdout or "") + (completed.stderr or "")
    lowered = output.lower()
    if "script error" in lowered or "parse error" in lowered or "failed to load" in lowered:
        emit_output(completed)
        raise CheckError("GDScript suite reported script errors")
    if "PASS (" not in output:
        emit_output(completed)
        raise CheckError("GDScript suite did not report a PASS line")
    for line in output.splitlines():
        if line.startswith("PASS ("):
            print(line.strip())
            return


def check_live_integration(godot: Path) -> None:
    if not LIVE_TESTS_FILE.is_file():
        raise CheckError(f"live integration test not found: {LIVE_TESTS_FILE}")
    environment = os.environ.copy()
    environment["GODOT_BIN"] = str(godot)
    environment.setdefault("MOCK_PYTHON", sys.executable)
    environment["PYTHONUTF8"] = "1"
    environment["PYTHONIOENCODING"] = "utf-8"
    try:
        completed = subprocess.run(
            [sys.executable, "-m", "pytest", str(LIVE_TESTS_FILE), "-q"],
            cwd=PROJECT_DIR,
            env=environment,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=INTEGRATION_TIMEOUT_SECONDS,
            check=False,
        )
    except subprocess.TimeoutExpired as exc:
        raise CheckError(
            f"live mock integration timed out after {INTEGRATION_TIMEOUT_SECONDS}s"
        ) from exc
    except OSError as exc:
        raise CheckError(f"Failed to start live mock integration: {exc}") from exc
    output = (completed.stdout or "") + (completed.stderr or "")
    if completed.returncode != 0:
        emit_output(completed)
        raise CheckError(f"Live mock integration failed with exit code {completed.returncode}")
    lowered = output.lower()
    if "script error" in lowered or "parse error" in lowered or "failed to load" in lowered:
        emit_output(completed)
        raise CheckError("Live mock integration reported script errors")
    if "skipped" in lowered:
        emit_output(completed)
        raise CheckError("Live mock integration skipped the Godot layer")
    if "passed" not in lowered:
        emit_output(completed)
        raise CheckError("Live mock integration did not report a pass")
    summary = output.strip().splitlines()
    print(summary[-1] if summary else "live mock integration: ok")


def check_contracts_tests() -> None:
    if not CONTRACTS_TESTS_DIR.is_dir():
        raise CheckError(f"contracts pytest directory not found: {CONTRACTS_TESTS_DIR}")
    try:
        completed = subprocess.run(
            [sys.executable, "-m", "pytest", str(CONTRACTS_TESTS_DIR), "-q"],
            cwd=PROJECT_DIR,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=CONTRACTS_TIMEOUT_SECONDS,
            check=False,
        )
    except subprocess.TimeoutExpired as exc:
        raise CheckError(
            f"contracts/chat_v1 pytest timed out after {CONTRACTS_TIMEOUT_SECONDS}s"
        ) from exc
    except OSError as exc:
        raise CheckError(f"Failed to start contracts pytest: {exc}") from exc
    if completed.returncode != 0:
        emit_output(completed)
        raise CheckError(f"contracts/chat_v1 pytest failed with exit code {completed.returncode}")
    summary = (completed.stdout or "").strip().splitlines()
    print(summary[-1] if summary else "contracts/chat_v1 pytest: ok")


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--godot",
        type=Path,
        default=os.environ.get("GODOT_BIN"),
        help="Path to a Godot 4.7.1 executable (or set GODOT_BIN).",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    if args.godot is None:
        print("error: --godot is required (or set GODOT_BIN)", file=sys.stderr)
        return 2
    godot = Path(args.godot)
    if not godot.is_file():
        print(f"error: Godot executable not found: {godot}", file=sys.stderr)
        return 2
    if not (PROJECT_DIR / "project.godot").is_file():
        print(f"error: project.godot missing in {PROJECT_DIR}", file=sys.stderr)
        return 2
    try:
        print(f"Godot: {godot}")
        check_import(godot)
        print("Import: ok")
        check_tests(godot)
        check_live_integration(godot)
        print("Live integration: ok")
        check_contracts_tests()
        print("Contracts tests: ok")
    except CheckError as exc:
        print(f"FAILED: {exc}", file=sys.stderr)
        return 1
    print("All mobile client checks passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
