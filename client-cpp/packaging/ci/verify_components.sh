#!/usr/bin/env bash
# 安装到显式工作目录，逐组件校验；不运行宿主、不安装服务。
set -Eeuo pipefail
if (($# < 4 || $# > 5)); then
    echo "Usage: bash $0 <build-dir> <workspace> <arm64|x86_64> <target-rootfs> [arch-depends-dir]" >&2
    exit 2
fi
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
build_dir=$(realpath -- "$1")
workspace=$(realpath -m -- "$2")
architecture=$3
target_root=$(realpath -- "$4")
[[ $architecture == arm64 || $architecture == x86_64 ]] || exit 2
[[ ! -e $workspace ]] || { echo "Use a fresh staging workspace: $workspace" >&2; exit 2; }
arguments=()
for component in core audio live2d; do
    stage="$workspace/$component"
    mkdir -p -- "$stage"
    DESTDIR="$stage" cmake --install "$build_dir" --prefix /usr --component "$component"
    arguments+=(--component "$component=$stage")
done
if (($# == 5)); then arguments+=(--arch-depends-dir "$5"); fi
python3 "$root/packaging/ci/verify_elf_closure.py" "${arguments[@]}" \
    --architecture "$architecture" --target-root "$target_root" --build-cache "$build_dir/CMakeCache.txt"
