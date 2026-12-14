#!/usr/bin/env bash
# 用法：SOURCE_DATE_EPOCH=<固定时间戳> bash packaging/arch/prepare_source.sh <仓库外的新目录>
# 归档当前审阅过的源码（包括未提交修改），并把真实校验值写入输出 PKGBUILD。
set -Eeuo pipefail
(($# == 1)) || { echo "Usage: SOURCE_DATE_EPOCH=<epoch> bash $0 <new-output-directory>" >&2; exit 2; }
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
output=$(realpath -m -- "$1")
case "$output/" in "$root/"*) echo 'Output must be outside the source tree.' >&2; exit 2;; esac
[[ ! -e $output ]] || { echo "Output already exists: $output" >&2; exit 2; }
[[ ${SOURCE_DATE_EPOCH:-} =~ ^[0-9]+$ ]] || { echo 'Set a fixed SOURCE_DATE_EPOCH (for example git show -s --format=%ct HEAD).' >&2; exit 2; }
mkdir -p -- "$output"
archive="$output/agentluo-cpp-0.1.0.tar.gz"
# 不归档构建目录、本地截图、工作流记录、可选专有 SDK；不下载或引入 vendor。
tar --sort=name --mtime="@$SOURCE_DATE_EPOCH" --owner=0 --group=0 --numeric-owner \
    --exclude='./build' --exclude='./obj-*' --exclude='./.shots' --exclude='./.git' --exclude='./.codex' \
    --exclude='./.refactor' --exclude='./.github/modernize' --exclude='./third_party/*/.git' \
    --exclude='./device-verification-*.log' --exclude='./CMakeUserPresets.json' \
    --exclude='./.agents' --exclude='./debian' --exclude='__pycache__' --exclude='*.pyc' \
    --exclude='./third_party/CubismSdkForNative' \
    --exclude='./third_party/IXWebSocket/test' --exclude='./third_party/imgui/examples' \
    --transform='s,^\.,agentluo-cpp-0.1.0,' -C "$root" -cf - . | gzip -n > "$archive"
digest=$(sha256sum "$archive")
digest=${digest%% *}
[[ $digest =~ ^[a-f0-9]{64}$ ]] || exit 1
sed "s/GENERATE_WITH_prepare_source.sh/$digest/" "$root/packaging/arch/PKGBUILD" > "$output/PKGBUILD"
printf '%s  %s\n' "$digest" "${archive##*/}" > "$output/SHA256SUMS"
printf 'Prepared %s\nRun: cd %q && sha256sum -c SHA256SUMS && makepkg --verifysource && makepkg\n' "$archive" "$output"
