#!/usr/bin/env bash
# Run only with a native Linux compiler (for this workspace: inside WSL).
set -euo pipefail
if [[ "$(uname -s)" != Linux ]]; then
  printf '%s\n' 'identity regressions require Linux/WSL' >&2
  exit 1
fi
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
build="${1:-$root/build/tspi3m-dev}"
case "$build" in /*) ;; *) build="$root/$build" ;; esac
cd "$root"
cmake --build "$build" -j2 --target test_call_identity_regression \
    test_preferences_identity_regression \
    test_data_transfer_identity_regression \
    test_dynamics_identity_regression \
    test_preferences_capacity
ctest --test-dir "$build" --output-on-failure --no-tests=error \
    -R '^(call_identity_regression|preferences_identity_regression|data_transfer_identity_regression|dynamics_identity_regression|preferences_capacity)$'
