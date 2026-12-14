#!/usr/bin/env bash
# Linux only. Dependencies: C++20 compiler, CMake >=3.21, Python3, GTest,
# nlohmann-json >=3.10, curl >=7.81, OpenSSL >=3.0 and SQLite3 development packages.
set -euo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
cd -- "$repo"
build_root=${1:-build/sync-media-identity}
options=(-DAGENTLUO_BUILD_TESTS=ON -DAGENTLUO_DYNAMIC_MODULES=ON -DCMAKE_BUILD_TYPE=Debug)
for module in AUTH CODEC_FFMPEG CHAT_WS DYNAMICS AUDIO CALL DISPLAY_SDL2 INPUT_TOUCH LIVE2D UI_SHELL DEBUG_PANEL \
              LOCAL_IPC PAIRING PREFERENCES AVATARS DATA_TRANSFER CLIENT_LLM AUDIO_REPLAY LOCAL_UX \
              DIAGNOSTICS DEVICE_HEALTH; do
    options+=("-DENABLE_MOD_${module}=OFF")
done

# Build the actual optional module targets too, rather than only the test's included implementation.
for mode in both sqlite-only memory-only; do
    memory=ON
    sqlite=ON
    targets=(test_sync_media_identity test_http_capacity)
    if [[ $mode == sqlite-only ]]; then
        memory=OFF
        targets+=(mod_sync_sqlite)
    elif [[ $mode == memory-only ]]; then
        sqlite=OFF
        targets+=(mod_sync_memory)
    else
        targets+=(mod_sync_memory mod_sync_sqlite)
    fi
    build="$build_root/$mode"
    cmake -S . -B "$build" "${options[@]}" \
        "-DENABLE_MOD_SYNC_MEMORY=$memory" "-DENABLE_MOD_SYNC_SQLITE=$sqlite"
    cmake --build "$build" --parallel 2 --target "${targets[@]}"
    ctest --test-dir "$build" -R '^(sync_media_identity|http_capacity)$' \
        --output-on-failure --no-tests=error
done
