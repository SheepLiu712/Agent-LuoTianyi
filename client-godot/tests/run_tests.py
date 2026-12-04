from __future__ import annotations

import argparse
import os
import queue
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import xml.etree.ElementTree as ET
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path


PROJECT = Path(__file__).resolve().parents[1]
GROUPS = ("unit", "storage", "session", "contract", "scenes")
BAD_LOG = re.compile(r"FAIL |SCRIPT ERROR|Parse Error|ERROR:")
PASS_LOG = re.compile(r"(?m)^PASS \S+")


@dataclass
class Result:
    group: str
    script: str
    elapsed: float = 0.0
    message: str = ""
    log: str = ""
    returncode: int | None = None

    @property
    def passed(self) -> bool:
        return not self.message


def arguments() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Run isolated Godot SceneTree tests.")
    parser.add_argument("--godot", required=True, type=Path)
    parser.add_argument("--group", choices=(*GROUPS, "all"), default="all")
    parser.add_argument("--script")
    parser.add_argument("--gpu", action="store_true")
    parser.add_argument("--timeout", type=float, default=60)
    parser.add_argument("--app-timeout", type=float, default=180)
    parser.add_argument("--junit-xml", type=Path)
    parser.add_argument("--self-check", action="store_true")
    parser.add_argument("--verbose", action="store_true")
    options = parser.parse_args()
    if options.timeout <= 0 or options.app_timeout <= 0:
        parser.error("timeouts must be positive")
    return options


def discover(options: argparse.Namespace) -> list[tuple[str, str]]:
    if options.self_check:
        return [("support", "res://tests/support/self_check_fail.gd")]
    if options.script:
        if not options.script.startswith("res://tests/"):
            raise ValueError("--script must begin with res://tests/")
        relative = Path(options.script.removeprefix("res://"))
        script = (PROJECT / relative).resolve()
        if not script.is_relative_to((PROJECT / "tests").resolve()) or script.suffix != ".gd":
            raise ValueError("--script must refer to a .gd file inside tests/")
        if not script.is_file():
            raise ValueError(f"test script does not exist: {options.script}")
        relative = script.relative_to(PROJECT)
        return [(relative.parts[1], "res://" + relative.as_posix())]
    cases = []
    for group in GROUPS if options.group == "all" else (options.group,):
        directory = PROJECT / "tests" / group
        for script in sorted(directory.rglob("*.gd")):
            cases.append((group, "res://" + script.relative_to(PROJECT).as_posix()))
    return cases


def process_options() -> dict:
    if os.name == "nt":
        return {"creationflags": subprocess.CREATE_NO_WINDOW | subprocess.CREATE_NEW_PROCESS_GROUP}
    return {"start_new_session": True}


def stop_process(process: subprocess.Popen) -> None:
    if process.poll() is None:
        if os.name != "nt":
            os.killpg(process.pid, signal.SIGTERM)
        else:
            process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            if os.name == "nt":
                subprocess.run(
                    ["taskkill", "/PID", str(process.pid), "/T", "/F"],
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                    creationflags=subprocess.CREATE_NO_WINDOW, timeout=5, check=False,
                )
            else:
                os.killpg(process.pid, signal.SIGKILL)
            if process.poll() is None:
                process.kill()
            process.wait(timeout=5)
    if process.poll() is None:
        raise RuntimeError(f"child process {process.pid} is still running")


class Fixture:
    def __init__(self, environment: dict[str, str], log_path: Path):
        self.environment = environment
        self.log_path = log_path
        self.process: subprocess.Popen | None = None
        self.reader: threading.Thread | None = None
        self.lines: list[str] = []
        self.pending: queue.Queue[str | None] = queue.Queue()

    def read_output(self) -> None:
        assert self.process is not None and self.process.stdout is not None
        for line in self.process.stdout:
            self.lines.append(line)
            self.pending.put(line)
        self.pending.put(None)

    def start(self, deadline: float) -> dict[str, str]:
        server = PROJECT / "tests" / "fixtures" / "server.py"
        if not server.is_file():
            raise RuntimeError(f"contract fixture is missing: {server}")
        self.process = subprocess.Popen(
            [sys.executable, "-u", str(server), "--port", "0"], cwd=PROJECT, env=self.environment,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
            encoding="utf-8", errors="replace", **process_options(),
        )
        self.reader = threading.Thread(target=self.read_output, daemon=True)
        self.reader.start()
        ready = None
        ca = ""
        startup_deadline = min(deadline, time.monotonic() + 20)
        while time.monotonic() < startup_deadline:
            try:
                line = self.pending.get(timeout=max(0.001, startup_deadline - time.monotonic()))
            except queue.Empty:
                break
            if line is None:
                raise RuntimeError("contract fixture exited before CA and READY: " + "".join(self.lines))
            text = line.strip()
            if text.startswith("CA="):
                ca = text[3:]
            match = re.fullmatch(
                r"READY http=(\d+) ws=(\d+) tls=(\d+)(?: untrusted_tls=(\d+))?", text
            )
            if match:
                ready = match.groups()
            if ready and ca:
                return self.fixture_environment(ready, ca)
        raise RuntimeError("contract fixture startup timed out waiting for CA and READY (limit 20s)")

    def fixture_environment(self, ports: tuple[str, ...], ca: str) -> dict[str, str]:
        if not all(0 < int(port) < 65536 for port in ports if port):
            raise RuntimeError("contract fixture reported invalid ports")
        environment = {
            "GODOT_TEST_SERVER": f"http://127.0.0.1:{ports[0]}",
            "GODOT_TEST_WS_SERVER": f"ws://127.0.0.1:{ports[1]}",
            "GODOT_TEST_TLS_SERVER": f"https://127.0.0.1:{ports[2]}",
            "GODOT_TEST_TLS_CA": ca,
        }
        if len(ports) > 3 and ports[3]:
            environment["GODOT_TEST_TLS_UNTRUSTED_SERVER"] = f"https://127.0.0.1:{ports[3]}"
        return environment

    def close(self) -> None:
        if self.process is not None:
            if self.process.stdin is not None:
                try:
                    self.process.stdin.close()
                except OSError:
                    pass
            stop_process(self.process)
            if self.reader is not None:
                self.reader.join(timeout=5)
            if self.process.stdout is not None:
                self.process.stdout.close()
        self.log_path.write_text("".join(self.lines), encoding="utf-8")


def run_case(group: str, script: str, options: argparse.Namespace,
             environment: dict[str, str], deadline: float) -> Result:
    result = Result(group, script)
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        result.message = "application timeout: script was not started"
        return result
    started = time.monotonic()
    process = None
    try:
        process = subprocess.Popen(
            [str(options.godot.resolve()), "--headless", "--path", str(PROJECT), "--script", script],
            cwd=PROJECT, env=environment, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True, encoding="utf-8", errors="replace", **process_options(),
        )
        try:
            result.log, _ = process.communicate(timeout=min(options.timeout, remaining))
        except subprocess.TimeoutExpired:
            stop_process(process)
            result.log, _ = process.communicate(timeout=5)
            result.message = "application timeout" if remaining <= options.timeout else "script timeout"
        result.returncode = process.returncode
        if not result.message:
            if process.returncode != 0:
                result.message = f"Godot exited with code {process.returncode}"
            elif BAD_LOG.search(result.log):
                result.message = "Godot log contains a failure or engine error"
            elif not PASS_LOG.search(result.log):
                result.message = "Godot log contains no PASS case"
    except (OSError, subprocess.SubprocessError) as error:
        result.message = str(error)
    finally:
        if process is not None:
            stop_process(process)
        result.elapsed = time.monotonic() - started
    return result


def record(result: Result, log_directory: Path, verbose: bool) -> None:
    script_path = Path(result.script.removeprefix("res://tests/"))
    name = "-".join(script_path.with_suffix("").parts)
    if name.startswith(result.group + "-"):
        name = name[len(result.group) + 1:]
    log_path = log_directory / f"{result.group}-{name}.log"
    log_path.write_text(result.log + (f"\nRUNNER: {result.message}\n" if result.message else ""), encoding="utf-8")
    if result.log and (verbose or not result.passed):
        print(result.log, end="" if result.log.endswith("\n") else "\n")
    if result.message:
        print(f"FAIL runner: {result.script}: {result.message}")
    status = "PASS" if result.passed else "FAIL"
    print(f"RESULT group={result.group} script={result.script} status={status} time={result.elapsed:.3f}")


def write_junit(path: Path, results: list[Result], elapsed: float) -> None:
    root = ET.Element("testsuites", tests=str(len(results)),
                      failures=str(sum(not result.passed for result in results)), time=f"{elapsed:.3f}")
    for group in dict.fromkeys(result.group for result in results):
        cases = [result for result in results if result.group == group]
        suite = ET.SubElement(root, "testsuite", name=group, tests=str(len(cases)),
                              failures=str(sum(not result.passed for result in cases)),
                              time=f"{sum(result.elapsed for result in cases):.3f}")
        for result in cases:
            case = ET.SubElement(suite, "testcase", classname=group, name=result.script,
                                 time=f"{result.elapsed:.3f}")
            if not result.passed:
                ET.SubElement(case, "failure", message=xml_text(result.message)).text = xml_text(result.log)
            ET.SubElement(case, "system-out").text = xml_text(result.log)
    path.parent.mkdir(parents=True, exist_ok=True)
    ET.indent(root)
    ET.ElementTree(root).write(path, encoding="utf-8", xml_declaration=True)


def xml_text(text: str) -> str:
    return "".join(character for character in text if character in "\t\n\r" or
                   0x20 <= ord(character) <= 0xD7FF or 0xE000 <= ord(character) <= 0xFFFD or
                   0x10000 <= ord(character) <= 0x10FFFF)


def summary(results: list[Result], groups: list[str], elapsed: float) -> None:
    print("GROUP       CASES  PASS  FAIL  TIME(s)")
    for group in dict.fromkeys([*groups, *(result.group for result in results)]):
        cases = [result for result in results if result.group == group]
        passed = sum(result.passed for result in cases)
        print(f"{group:<11} {len(cases):>5} {passed:>5} {len(cases) - passed:>5} "
              f"{sum(result.elapsed for result in cases):>8.3f}")
    print(f"TOTAL cases={len(results)} pass={sum(result.passed for result in results)} "
          f"fail={sum(not result.passed for result in results)} time={elapsed:.3f}s")


def execute(options: argparse.Namespace, cases: list[tuple[str, str]], environment: dict[str, str],
            deadline: float, log_directory: Path) -> list[Result]:
    results = []
    fixture = None
    fixture_error = ""
    try:
        for group, script in cases:
            if group != "contract" and fixture is not None:
                fixture.close()
                fixture = None
            if group == "contract" and fixture is None and not fixture_error and time.monotonic() < deadline:
                fixture = Fixture(environment, log_directory / "contract-fixture.log")
                try:
                    environment.update(fixture.start(deadline))
                except (OSError, RuntimeError, subprocess.SubprocessError) as error:
                    fixture_error = str(error)
                    fixture.close()
                    fixture = None
            if group == "contract" and fixture_error:
                result = Result(group, script, message=fixture_error)
            elif group == "contract" and fixture is not None and fixture.process.poll() is not None:
                result = Result(group, script, message="contract fixture exited unexpectedly")
            else:
                result = run_case(group, script, options, environment, deadline)
            results.append(result)
            record(result, log_directory, options.verbose)
    finally:
        if fixture is not None:
            fixture.close()
    return results


def main() -> int:
    options = arguments()
    started = time.monotonic()
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S.%fZ")
    log_directory = PROJECT / "artifacts" / "logs" / f"tests-{stamp}"
    log_directory.mkdir(parents=True)
    print(f"Test logs: {log_directory}", flush=True)
    temporary_root = Path(tempfile.mkdtemp(prefix="godot-tests-"))
    results = []
    try:
        environment = os.environ.copy()
        for name in ("APPDATA", "LOCALAPPDATA"):
            directory = temporary_root / name.lower()
            directory.mkdir()
            environment[name] = str(directory)
        environment["GODOT_TEST_GPU"] = "1" if options.gpu else "0"
        environment["PYTHONIOENCODING"] = "utf-8"
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        try:
            cases = discover(options)
            if not cases:
                results = [Result("runner", "discovery", message="no test cases")]
                print("FAIL runner: no test cases")
            else:
                results = execute(options, cases, environment, started + options.app_timeout, log_directory)
        except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
            results.append(Result("runner", "execution", message=str(error)))
            print(f"FAIL runner: {error}")
    finally:
        shutil.rmtree(temporary_root, ignore_errors=True)
    elapsed = time.monotonic() - started
    groups = list(GROUPS) if options.group == "all" and not options.script and not options.self_check else []
    summary(results, groups, elapsed)
    if options.junit_xml:
        write_junit(options.junit_xml, results, elapsed)
    if options.self_check:
        detected = len(results) == 1 and not results[0].passed and results[0].returncode not in (None, 0)
        detected = detected and bool(re.search(r"(?m)^FAIL self_check_fail:", results[0].log))
        detected = detected and "intentional failure for runner self-check" in results[0].log
        print("SELF-CHECK OK: failure detected" if detected else "SELF-CHECK BROKEN")
        return 1 if detected else 2
    return int(any(not result.passed for result in results))


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    raise SystemExit(main())
