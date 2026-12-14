# AgentLuo 0.1.0：Debian / Ubuntu 分包指南

面向 Debian 12 与 Ubuntu 24.04，架构限 amd64/arm64。Ubuntu 22.04 启用 codec 需另行提供 FFmpeg 5.1+。所有命令从仓库根在对应架构 Linux 环境执行。WSL x86_64 已完成 `tspi3m-dev` 构建与 53 项 CTest。发行版打包、systemd 和板端验收另见 [交接文档](../../docs/HANDOFF.md#phase7-batch1-4)。

## 依赖与原生构建

[control](control) 为依赖准据：CMake≥3.21、G++≥10/C++20、JSON≥3.10、OpenSSL≥3.0、curl≥7.81、FFmpeg≥5.1、SDL≥2.0.20。启用 codec 还会检查 FFmpeg API，不以包名代替版本核验。

`debian-arm64-desktop`、`ubuntu-arm64-desktop` 和 `arch-arm64-desktop` 使用 `tspi3m-release.json`，要求目标架构的 SDL2、EGL 和 GLES。需要真实模型的构建可传入 `-DAGENTLUO_REQUIRE_CUBISM=ON`，配置阶段会检查匹配的 Cubism SDK 与 Core。

```bash
sudo apt-get update
sudo apt-get install build-essential debhelper cmake ninja-build pkg-config \
  nlohmann-json3-dev libssl-dev libcurl4-openssl-dev libsqlite3-dev zlib1g-dev \
  libasound2-dev libavcodec-dev libavformat-dev libavutil-dev libswresample-dev \
  libsdl2-dev libegl-dev libgles-dev libpng-dev \
  libgtest-dev python3 python3-aiohttp python3-cryptography

# 确认根 debian/ 没有需要保留的本地改动后复制
mkdir -p debian
cp -a packaging/debian/. debian/
chmod +x debian/rules debian/agentluo-cpp-core.postinst
dpkg-buildpackage -b -us -uc
```

[rules](rules) 经 dh_auto_configure 使用干净构建目录中全部模块默认 ON 的配置，显式固定动态模式和 headless 默认 profile；不调用隐藏 preset。一次完整构建后按组件拆包，不是分别编译三次。默认构建包含测试；确需跳过时，两变量同时设置，前者控制执行、后者控制测试依赖：

```bash
DEB_BUILD_OPTIONS=nocheck DEB_BUILD_PROFILES=nocheck \
  dpkg-buildpackage -b -us -uc
```

跳过测试不等于通过。Windows 无法设置 Unix 可执行位，chmod 必须在 Linux 执行。源码包格式为 native，版本 0.1.0。安装元数据见 [changelog](changelog)、[source/format](source/format)。

即使只准备安装 core 包，打包阶段仍需完整音频及显示开发依赖；“按需依赖”描述模块裁剪构建，不表示这套分包规则会自动省略其余组件。只跳过测试时，可不安装受 nocheck 约束的 GTest 及两个 Python 测试库；Python 仍用于安装闭包检查，其余依赖不因此消失。ARM64 chroot 必须使用目标用户空间和目标库，不能混入 WSL 的 x86_64 库；交叉构建与原生打包不是同一个流程。

## 安装与 ABI

| 包 | 内容与关系 |
| --- | --- |
| agentluo-cpp-core | `agentluo-cpp`、零第三方依赖内核、核心模块与 profiles，默认 headless |
| agentluo-cpp-audio | `audio`、`call`、`codec_ffmpeg`、`audio_replay`，精确依赖同版 core |
| agentluo-cpp-live2d | `display_sdl2`、`input_touch`、`live2d`、`ui_shell`、`debug_panel`，精确依赖同版 core/audio |

```bash
arch=$(dpkg --print-architecture)
sudo apt-get install "../agentluo-cpp-core_0.1.0_${arch}.deb" \
  "../agentluo-cpp-audio_0.1.0_${arch}.deb" \
  "../agentluo-cpp-live2d_0.1.0_${arch}.deb"
```

宿主安装到 `/usr/bin/agentluo-cpp`，插件安装到 `/usr/lib/agentluo/modules`。模块 ABI **v5** 校验内核布局与标准库指纹，公共契约 **5.0** 另行校验 JSON 布局与版本。宿主、内核和模块应整套升级。安装 profile 来自构建目录副本，`headless-speaker.json` 的 codec 开关及禁用 `debug_panel`/`input_touch` 时的对应项随构建选项自动生成。

Debian、Arch 和 `verify_components.sh` 通过 `--build-cache` 传入 `CMakeCache.txt`。检查器按 `AGENTLUO_BUILD_TIER` 检查直接与间接 `DT_NEEDED`，宿主禁止直接依赖 `libmod_*.so`。`minimal-pcm` 禁止 SQLite，`headless` 禁止 ALSA，两层都禁止 FFmpeg、SDL2、EGL、GLES 和 Cubism。`voice-headless` 属于 `audio` 层。完整分包构建属于 `desktop` 层，即使默认运行 `headless.json` 也按实际构建层检查。

手工复验可用 `--profile-tier minimal` 或 `--profile-tier headless` 追加禁用规则。`--forbidden-libs` 接受逗号分隔的库名片段，忽略大小写，可重复指定。单测入口为 `python3 packaging/ci/test_verify_elf_closure.py`。

## systemd 配置与 profile

audio 包提供无屏系统服务 `agentluo-voice.service`，使用 `voice-headless.json`。live2d 包提供图形用户服务 `agentluo-voice-session.service`，使用 `tspi3m-voice.json`，默认显示语音舞台和未登录配对二维码。按部署形态选择其一，图形会话和设备权限见 [语音部署指南](../systemd/voice-deployment.md)。

[unit](../systemd/agentluo.service) 使用 agentluo 用户、audio 附加组与受限目录；postinst 创建账户和数据目录。服务不自动启动或启用。先编辑 `/etc/agentluo/agentluo.env`，设置实际地址与 CA；[示例](../systemd/agentluo.env) 默认只有注释：

```ini
AGENTLUO_SERVER_URL=https://your-server.example
AGENTLUO_CA_FILE=/etc/ssl/certs/ca-certificates.crt
```

ExecStart 固定传入 headless，故 AGENTLUO_PROFILE 环境变量不能替换它。切换 PCM profile 先安装 audio 包，执行 `sudo systemctl edit agentluo`，填写完整覆盖：

```ini
[Service]
ExecStart=
ExecStart=/usr/bin/agentluo-cpp --profile /usr/share/agentluo/profiles/minimal-pcm-speaker.json --module-dir /usr/lib/agentluo/modules --data-dir /var/lib/agentluo --cache-dir /var/cache/agentluo --runtime-dir /run/agentluo
```

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now agentluo
sudo systemctl restart agentluo
sudo systemctl status agentluo --no-pager
journalctl -u agentluo -b --no-pager
```

minimal PCM 不含 codec，通话可用但 AAC 编码明确报错；内存配额不是 RSS 保证。desktop diagnose 必须在真实图形会话验收，不能以 headless/Stub 代替 GPU/ALSA 实机结果。

服务配置目录为 `/etc/agentluo`，数据、缓存、运行目录分别为 `/var/lib/agentluo`、`/var/cache/agentluo`、`/run/agentluo`；目录权限为 0750，环境文件为 0640。保留账户所有权，不要用放宽全局权限解决启动失败。排障时保留服务日志与诊断输出，并分别确认网络证书、路径解析和模块降级原因，不能仅凭进程存活认定验收成功。

## Arch 与许可边界

Arch 使用 [PKGBUILD](../arch/PKGBUILD)，在相应架构的 Arch 环境以普通用户构建。本地快照可按下列命令准备；排除旧产物、第三方测试夹具及可选 SDK：

```bash
pkgwork="$(mktemp -d)/source"
SOURCE_DATE_EPOCH=$(git show -s --format=%ct HEAD) \
  bash packaging/arch/prepare_source.sh "$pkgwork"
cd "$pkgwork"
sha256sum -c SHA256SUMS
makepkg --verifysource
makepkg
```

build() 即使在 --nocheck 下也会检查每组件 ELF 闭包，并将实际系统库所属包锁为精确版本；check() 开测试并重建/CTest。模板不能直接打包；准备脚本归档当前源码并计算真实 SHA-256，不含可选 SDK，不下载 vendor。更新锁定的运行库时需要在一致的目标环境重新构包。

[copyright](copyright) 已包含 IXWebSocket/ImGui 上游文本，但项目整体授权未指定；不推定存在根 LICENSE 或可再分发权。仓库不含 Cubism SDK/模型，安装 live2d 包不代表具备真实模型或其授权。
