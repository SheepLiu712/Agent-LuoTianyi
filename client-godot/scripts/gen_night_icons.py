#!/usr/bin/env python3
"""从日间线性图标派生夜间图标集。

夜间版只替换描边/填充颜色，几何、viewBox、线帽与描边宽度原样保留，便于按主题
整组替换而不产生视觉跳动。色板与取舍依据见 assets/ui/icons/night/README.md。

用法：
    python scripts/gen_night_icons.py           # 生成或刷新夜间图标
    python scripts/gen_night_icons.py --check   # 只校验，不写文件（有差异时退出码 1）
"""

from __future__ import annotations

import argparse
import re
import sys
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCE_DIR = ROOT / "assets" / "ui" / "icons"
OUTPUT_DIR = SOURCE_DIR / "night"

# 角色 -> 夜间色值；每个源文件只允许出现一种颜色（见校验）。
NIGHT_PALETTE = {
    "ink": "#E3EDF3",       # 原 #304553，对齐 Tokens.SETTINGS_INK_DARK
    "disabled": "#74889A",  # 原 #93A5B3，深色表面 ≥3:1 但明显弱于可用态
    "on_accent": "#F5FAFE", # 原 #FFFFFF，供运行时 modulate 着色
    "accent": "#8CD8FF",    # 原 #168AC2，对齐激活态强调色
    "warm": "#F5D494",      # 原 #F4C86A，对齐 Tokens 警告墨色
}

# 源色 -> 角色；按文件判定，避免依赖文件名前缀。
SOURCE_COLOR_ROLES = {
    "#304553": "ink",
    "#93A5B3": "disabled",
    "#FFFFFF": "on_accent",
    "#168AC2": "accent",
    "#F4C86A": "warm",
}

HEX_COLOR = re.compile(r"#[0-9A-Fa-f]{6}")


def detect_role(text: str, name: str) -> str:
    colors = {match.upper() for match in HEX_COLOR.findall(text)}
    if len(colors) != 1:
        raise ValueError(f"{name}: 期望单一源色，实际为 {sorted(colors)}")
    color = colors.pop()
    if color not in SOURCE_COLOR_ROLES:
        raise ValueError(f"{name}: 未登记的源色 {color}")
    return SOURCE_COLOR_ROLES[color]


def build_night_svg(text: str, role: str) -> str:
    return HEX_COLOR.sub(NIGHT_PALETTE[role], text)


def main() -> int:
    parser = argparse.ArgumentParser(description="派生夜间图标集")
    parser.add_argument("--check", action="store_true", help="只校验，不写文件")
    args = parser.parse_args()

    sources = sorted(SOURCE_DIR.glob("*.svg"))
    if not sources:
        print(f"No source icons found: {SOURCE_DIR}", file=sys.stderr)
        return 2

    counts: Counter[str] = Counter()
    changed: list[str] = []
    stale: list[str] = []

    for source in sources:
        text = source.read_text(encoding="utf-8")
        role = detect_role(text, source.name)
        night_text = build_night_svg(text, role)
        counts[role] += 1

        target = OUTPUT_DIR / source.name
        if target.exists() and target.read_text(encoding="utf-8") == night_text:
            continue
        stale.append(source.name)
        if not args.check:
            target.write_text(night_text, encoding="utf-8")
            changed.append(source.name)

    if args.check:
        print(f"Source icons: {len(sources)}, stale night icons: {len(stale)}")
        for name in stale:
            print(f"  stale: {name}")
        return 1 if stale else 0

    print(f"Source icons: {len(sources)}, updated: {len(changed)} -> {OUTPUT_DIR}")
    for role, count in sorted(counts.items()):
        print(f"  {role:<9} {count:>3} -> {NIGHT_PALETTE[role]}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
