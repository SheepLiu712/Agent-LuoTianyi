#!/usr/bin/env bash
# Native Linux verification only. Configure options may follow the preset name.
set -Eeuo pipefail
if (($# < 1)); then
    echo "Usage: bash $0 <preset> [cmake configure options...]" >&2
    exit 2
fi
preset=$1
shift
[[ $preset =~ ^[a-zA-Z0-9_-]+$ ]] || { echo 'Invalid preset name' >&2; exit 2; }
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
if [[ $(uname -s) != Linux ]]; then echo 'This script requires Linux.' >&2; exit 2; fi
cd "$root"
workspace=$(mktemp -d "${TMPDIR:-/tmp}/agentluo-matrix.XXXXXXXX")
echo "Verification workspace: $workspace (retained for inspection)"
build_dir="$workspace/compile"
cmake --preset "$preset" -B "$build_dir" "$@"
cache="$build_dir/CMakeCache.txt"
processor=$(sed -n 's/^AGENTLUO_EXPECT_PROCESSOR:.*=//p' "$cache")
for system_file in "$build_dir"/CMakeFiles/*/CMakeSystem.cmake; do
    [[ -f $system_file ]] || continue
    processor=$(sed -n 's/^set(CMAKE_SYSTEM_PROCESSOR "\([^"]*\)")/\1/p' "$system_file")
done
machine=$(uname -m)
if [[ $processor =~ ^(arm64|aarch64)$ && $machine != aarch64 && $machine != arm64 ]] ||
   [[ $processor =~ ^(x86_64|amd64)$ && $machine != x86_64 && $machine != amd64 ]]; then
    echo 'Run verify_matrix.sh inside a native target environment; do not execute cross-built ELF files.' >&2
    exit 2
fi
cmake --build "$build_dir" --parallel "${CMAKE_BUILD_PARALLEL_LEVEL:-2}"
python3 "$root/packaging/ci/test_verify_elf_closure.py"
if grep -Eqi '^AGENTLUO_BUILD_TESTS:BOOL=(ON|1|YES|TRUE|Y)$' "$cache"; then
    ctest --test-dir "$build_dir" --output-on-failure --no-tests=error
else
    echo 'CTest: SKIP (AGENTLUO_BUILD_TESTS=OFF)'
fi
architecture=x86_64
if [[ $processor =~ ^(arm64|aarch64)$ ]]; then architecture=arm64; fi
bash "$root/packaging/ci/verify_components.sh" "$build_dir" "$workspace/components" "$architecture" /
stage="$workspace/full"
echo "Install stage: $stage (retained for inspection)"
# Ignore inherited DESTDIR, which would otherwise double-prefix this install.
env -u DESTDIR cmake --install "$build_dir" --prefix "$stage"
status=0
while IFS= read -r -d '' elf; do
    echo "ldd: $elf"
    if ! output=$(env -u LD_LIBRARY_PATH -u LD_PRELOAD ldd "$elf" 2>&1); then
        printf '%s\n' "$output" >&2
        status=1
    elif [[ $output == *'not found'* ]]; then
        printf '%s\n' "$output" >&2
        status=1
    fi
done < <(find "$stage" -type f \( -name 'agentluo-cpp' -o -name '*.so' -o -name '*.so.*' \) -print0)
((status == 0)) || exit 1
mkdir -p "$stage/verification-home" "$stage/verification-cwd"
# Clear path overrides: success must come from installed files and $ORIGIN.
cd "$stage/verification-cwd"
env -u LD_LIBRARY_PATH -u LD_PRELOAD -u AGENTLUO_PROFILE -u AGENTLUO_CONFIG_DIR \
    -u AGENTLUO_MODULE_DIR -u AGENTLUO_DATA_DIR -u AGENTLUO_CACHE_DIR \
    -u AGENTLUO_RUNTIME_DIR -u AGENTLUO_SOCKET_PATH -u AGENTLUO_CA_FILE -u AGENTLUO_SERVER_URL \
    HOME="$stage/verification-home" "$stage/bin/agentluo-cpp" --diagnose | tee "$stage/diagnose.log"
if ! grep -Fq "modules=$stage/" "$stage/diagnose.log" ||
   ! grep -Fq "config=$stage/share/agentluo/profiles" "$stage/diagnose.log"; then
    echo 'FAIL: diagnose did not resolve modules and profiles inside the staged installation.' >&2
    exit 1
fi
echo "PASS: $preset; per-component ELF closure, staged installation, ldd and diagnose"
