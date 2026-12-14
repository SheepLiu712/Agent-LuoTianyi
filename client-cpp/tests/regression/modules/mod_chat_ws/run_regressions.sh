#!/usr/bin/env bash
# 仅在 Linux/WSL 内用原生工具链运行。
set -euo pipefail
if [[ "$(uname -s)" != Linux ]]; then
    printf '%s\n' 'chat regressions require Linux/WSL' >&2
    exit 1
fi
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
build="${1:-$root/build/tspi3m-dev}"
case "$build" in /*) ;; *) build="$root/$build" ;; esac
cd "$root"
cmake --build "$build" -j2 --target test_chat_ws_regression
ctest --test-dir "$build" --output-on-failure --no-tests=error \
    -R '^(chat_ws_regression)$'
