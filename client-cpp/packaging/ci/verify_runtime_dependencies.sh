#!/usr/bin/env bash
# 原生 Linux 构建与 staging 回归，不安装系统文件、不启动宿主或服务。
set -Eeuo pipefail
if [[ $(uname -s) != Linux ]]; then
    echo 'This verification requires native Linux.' >&2
    exit 2
fi
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
preset=${1:-debian-x86_64-desktop}
sdk=${2:-"$root/third_party/CubismSdkForNative"}
[[ $preset =~ ^[a-zA-Z0-9_-]+$ ]] || { echo 'Invalid preset name' >&2; exit 2; }
[[ -f "$sdk/Core/include/Live2DCubismCore.h" ]] || { echo 'Cubism Core headers are required.' >&2; exit 2; }
workspace=$(mktemp -d "${TMPDIR:-/tmp}/agentluo-runtime-dependencies.XXXXXXXX")
echo "Verification workspace: $workspace (retained for inspection)"
cd "$root"
for dynamic in OFF ON; do
    build="$workspace/build-$dynamic"
    cmake --preset "$preset" -B "$build" \
        -DAGENTLUO_DYNAMIC_MODULES="$dynamic" -DBUILD_SHARED_LIBS:BOOL=ON \
        -DAGENTLUO_BUILD_TESTS=OFF -DENABLE_MOD_LIVE2D=ON \
        -DENABLE_MOD_CHAT_WS=ON -DENABLE_MOD_CALL=ON \
        -DAGENTLUO_CUBISM_SDK_DIR="$sdk"
    grep -Eq '^BUILD_SHARED_LIBS:BOOL=ON$' "$build/CMakeCache.txt"
    cmake --build "$build" --parallel "${CMAKE_BUILD_PARALLEL_LEVEL:-2}"
    architecture=$(uname -m)
    if [[ $architecture == aarch64 ]]; then architecture=arm64; fi
    bash "$root/packaging/ci/verify_components.sh" "$build" "$workspace/components-$dynamic" "$architecture" /
    for component in core full; do
        stage="$workspace/stage-$dynamic-$component"
        args=(--install "$build" --prefix "$stage")
        if [[ $component == core ]]; then args+=(--component core); fi
        env -u DESTDIR cmake "${args[@]}"
        core=$(find "$stage" -type f -name libLive2DCubismCore.so -print -quit)
        if [[ $dynamic == OFF || $component == full ]]; then
            [[ -n $core ]] || { echo "Cubism Core missing: $dynamic/$component" >&2; exit 1; }
            if [[ $dynamic == OFF ]]; then
                [[ $core == */agentluo/libLive2DCubismCore.so ]]
            else
                [[ $core == */agentluo/modules/libLive2DCubismCore.so ]]
            fi
        elif [[ -n $core ]]; then
            echo 'Dynamic Cubism Core leaked into the core component.' >&2
            exit 1
        fi
        while IFS= read -r -d '' elf; do
            dynamic_info=$(readelf -d "$elf")
            if [[ $dynamic_info == *libixwebsocket* ]]; then
                echo "Unexpected shared IX dependency: $elf" >&2
                exit 1
            fi
            dependencies=$(env -u LD_LIBRARY_PATH -u LD_PRELOAD ldd "$elf")
            if [[ $dependencies == *'not found'* ]]; then
                printf '%s\n' "$dependencies" >&2
                exit 1
            fi
            if grep -Eq '\(NEEDED\).*\[libLive2DCubismCore\.so\]' <<< "$dynamic_info"; then
                [[ $dependencies == *"libLive2DCubismCore.so => $stage/"* ]] || {
                    echo "Cubism resolved outside staging: $elf" >&2
                    exit 1
                }
            fi
        done < <(find "$stage" -type f \( -name agentluo-cpp -o -name '*.so' -o -name '*.so.*' \) -print0)
        if [[ $dynamic == OFF ]]; then
            readelf -d "$stage/bin/agentluo-cpp" | grep -Fq 'libLive2DCubismCore.so'
        fi
    done
done
echo 'PASS: static/dynamic Cubism staging and BUILD_SHARED_LIBS=ON with embedded IX'
