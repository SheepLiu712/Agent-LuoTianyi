"""Guards the Android-only OAEP probe entry point.

The probe itself only runs on Android (see ``oaep_android_probe.gd`` for the
copy-project procedure). On the workstation this test only proves the test
scene loads, the script compiles and it declines to run on a non-Android host,
so a broken probe cannot slip into the emulator acceptance step unnoticed.
"""

from __future__ import annotations

import os
import subprocess
from pathlib import Path

import pytest

PROJECT_DIR = Path(__file__).resolve().parents[2]
PROBE_SCENE = "res://tests/android/oaep_android_probe.tscn"
TIMEOUT_SECONDS = 180


@pytest.fixture(scope="module")
def godot_bin() -> str:
    configured = os.environ.get("GODOT_BIN", "").strip()
    if not configured:
        pytest.skip("未设置 GODOT_BIN，跳过 Android OAEP 探针的场景加载检查")
    path = Path(configured)
    if not path.is_file():
        pytest.skip(f"GODOT_BIN 指向的 Godot 不存在：{configured}")
    return str(path)


def test_probe_scene_loads_and_skips_on_desktop(godot_bin):
    try:
        completed = subprocess.run(
            [godot_bin, "--headless", "--path", str(PROJECT_DIR), PROBE_SCENE],
            cwd=str(PROJECT_DIR),
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=TIMEOUT_SECONDS,
        )
    except subprocess.TimeoutExpired:
        pytest.fail(f"Android OAEP 探针场景加载超时（{TIMEOUT_SECONDS}s）")
    output = (completed.stdout or "") + (completed.stderr or "")
    assert completed.returncode == 0, output
    assert "ANDROID_OAEP SKIP" in output, output
    assert "script error" not in output.lower(), output
