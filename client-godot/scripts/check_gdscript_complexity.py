from __future__ import annotations

import argparse
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

from gdtoolkit.parser import parser


ROOT = Path(__file__).resolve().parents[1]
LIMIT = 15
CONTROL_NODES = {
    "if_branch",
    "elif_branch",
    "for_stmt",
    "for_stmt_typed",
    "while_stmt",
    "test_expr",
}


@dataclass(frozen=True)
class FunctionComplexity:
    name: str
    line: int
    score: int


def _node_name(node: object) -> str:
    return str(getattr(node, "data", ""))


def _children(node: object) -> list[object]:
    return list(getattr(node, "children", []))


def _function_name(node: object, line: int) -> str:
    if _node_name(node) == "lambda":
        return f"<lambda@{line}>"
    header = next((child for child in _children(node) if _node_name(child) == "func_header"), None)
    if header is None:
        return f"<function@{line}>"
    tokens = [str(item) for item in _children(header)]
    return next((item for item in tokens if item not in {"func", "static"}), f"<function@{line}>")


def _descendants(node: object) -> list[object]:
    result: list[object] = []
    pending = _children(node)
    while pending:
        current = pending.pop()
        if _node_name(current) in {"func_def", "lambda"}:
            continue
        result.append(current)
        pending.extend(_children(current))
    return result


def _match_decisions(node: object) -> int:
    branches = [child for child in _children(node) if _node_name(child) == "match_branch"]
    decisions = len(branches)
    has_default = any("wildcard_pattern" in {_node_name(item) for item in _descendants(branch)} for branch in branches)
    return max(0, decisions - int(has_default))


def complexity_of(node: object) -> FunctionComplexity:
    line = int(getattr(getattr(node, "meta", None), "line", 1))
    name = _function_name(node, line)
    score = 1
    for child in _descendants(node):
        kind = _node_name(child)
        if kind in CONTROL_NODES:
            score += 1
        elif kind == "match_stmt":
            score += _match_decisions(child)
        elif kind in {"and_test", "or_test"}:
            score += sum(1 for token in _children(child) if str(token) in {"and", "or"})
    return FunctionComplexity(name, line, score)


def functions_in(source: str) -> list[FunctionComplexity]:
    tree = parser.parse(source, gather_metadata=True)
    return [complexity_of(node) for node in _function_nodes(tree)]


def _function_nodes(tree: object) -> list[object]:
    found: list[object] = []
    pending = [tree]
    while pending:
        node = pending.pop()
        if _node_name(node) in {"func_def", "lambda"}:
            found.append(node)
        pending.extend(_children(node))
    return sorted(found, key=lambda node: int(getattr(getattr(node, "meta", None), "line", 1)))


def _changed_lines(path: Path) -> set[int] | None:
    repo_root = Path(
        subprocess.run(
            ["git", "rev-parse", "--show-toplevel"],
            cwd=ROOT,
            check=True,
            capture_output=True,
            text=True,
            encoding="utf-8",
        ).stdout.strip()
    )
    relative = path.relative_to(repo_root).as_posix()
    result = subprocess.run(
        ["git", "diff", "--unified=0", "HEAD", "--", relative],
        cwd=repo_root,
        check=False,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    if result.returncode != 0:
        raise RuntimeError(result.stderr.strip() or "git diff failed")
    changed: set[int] = set()
    for line in result.stdout.splitlines():
        if not line.startswith("@@"):
            continue
        added = line.split("+")[1].split(" ", 1)[0]
        start, _, length = added.partition(",")
        first = int(start)
        count = int(length) if length else 1
        changed.update(range(first, first + count))
    return changed or None


def _selected(functions: list[FunctionComplexity], changed: set[int] | None) -> list[FunctionComplexity]:
    if changed is None:
        return functions
    lines = sorted(changed)
    selected: list[FunctionComplexity] = []
    for index, function in enumerate(functions):
        end = functions[index + 1].line - 1 if index + 1 < len(functions) else sys.maxsize
        if any(function.line <= line <= end for line in lines):
            selected.append(function)
    return selected


def _source_files(arguments: list[str]) -> list[Path]:
    if arguments:
        return [Path(item).resolve() for item in arguments]
    return sorted((ROOT / "src").rglob("*.gd")) + sorted((ROOT / "tests").rglob("*.gd"))


def main() -> int:
    cli = argparse.ArgumentParser(description="Check changed GDScript function complexity.")
    cli.add_argument("--all", action="store_true", help="check every GDScript function")
    cli.add_argument("paths", nargs="*")
    args = cli.parse_args()
    errors: list[str] = []
    checked = 0
    for path in _source_files(args.paths):
        source = path.read_text(encoding="utf-8")
        try:
            functions = functions_in(source)
            changed = None if args.all or args.paths else _changed_lines(path)
            for function in _selected(functions, changed):
                checked += 1
                if function.score > LIMIT:
                    errors.append(f"{path}:{function.line}: {function.name} complexity {function.score} > {LIMIT}")
        except Exception as error:  # Parser failures must fail the gate too.
            errors.append(f"{path}: complexity analysis failed: {error}")
    if errors:
        print("\n".join(errors))
        return 1
    print(f"GDScript complexity OK: {checked} functions checked, limit {LIMIT}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
