#!/usr/bin/env bash
# Run on the target board after a native test-enabled build.
set -uo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
preset=${1:-tspi3m-dev}
[[ $preset =~ ^[a-zA-Z0-9_-]+$ ]] || { echo 'Invalid preset name' >&2; exit 2; }
build_dir=${AGENTLUO_VERIFY_BUILD_DIR:-"$root/build/$preset"}
timestamp=$(date -u +%Y%m%dT%H%M%SZ)
report=${2:-"$root/device-verification-${preset}-${timestamp}-$$.log"}
mkdir -p -- "$(dirname -- "$report")" || exit 1
: > "$report" || exit 1
exec > >(tee "$report") 2>&1
echo "AgentLuo device verification: $(date -u --iso-8601=seconds)"
echo "Kernel: $(uname -sr) | Architecture: $(uname -m) | Preset: $preset"
echo "Build: $build_dir | Report: $report"
if [[ -r /etc/os-release ]]; then cat /etc/os-release; fi
status=0
run_step() {
    local label=$1 result
    shift
    printf '\n[%s] %s\n' "$(date -u --iso-8601=seconds)" "$label"
    "$@"
    result=$?
    if ((result == 0)); then echo "PASS: $label";
    else echo "FAIL: $label (exit $result)"; status=1; fi
}
if [[ ! -f $build_dir/CMakeCache.txt ]] ||
   ! grep -Eqi '^AGENTLUO_BUILD_TESTS:BOOL=(ON|1|YES|TRUE|Y)$' "$build_dir/CMakeCache.txt"; then
    echo 'FAIL: requires a configured AGENTLUO_BUILD_TESTS=ON target build.'
    status=1
else
    run_step 'CTest inventory' ctest --test-dir "$build_dir" -N
    run_step 'All registered CTest suites' ctest --test-dir "$build_dir" --output-on-failure --no-tests=error
fi
cd "$root" || exit 1
run_step 'Python Mock unittest' python3 -m unittest discover -s tests/integration/mock_server -p test_mock_server.py -v
host=${AGENTLUO_VERIFY_HOST:-"$build_dir/agentluo-cpp"}
run_step 'Host diagnose' "$host" --diagnose
echo "Completed: $(date -u --iso-8601=seconds) | Result: $([[ $status == 0 ]] && echo PASS || echo FAIL)"
exit "$status"
