# AgentLuo Client C++ (`agentluo-cpp`)

`client-cpp` 是 **Agent-LuoTianyi（洛天依 Agent）** 的 **C++20 模块化嵌入式 Linux 客户端**（当前版本 `0.1.0`）。项目以「零第三方依赖微内核 + 按需裁剪/热插拔业务模块（ABI v5 / 公共契约 5.0）」为核心，同一套代码既可裁剪为低配无屏纯 PCM 终端，也可扩展为带屏语音伴侣或完整 Linux 桌面客户端（SDL2 + EGL/GLES 3.2 + Dear ImGui + 可选 Cubism 5 Live2D）。

- **支持发行版与架构**：第一阶段正式支持 **Debian 12**、**Ubuntu 22.04/24.04 LTS**、**Arch Linux / ALARM**，覆盖 `x86_64` 与 `ARM64`（`aarch64`）。
- **参考硬件**：泰山派 3M（RK3576 / Mali-G52 / OpenGL ES 3.2，ARM64 Linux）。
- **运行平台**：Linux / POSIX（动态加载、信号主循环、Unix Socket、`/proc`、`/sys` 均依赖 POSIX，**不支持 Windows**）。
- **可执行产物**：构建产物为 `agentluo-cpp`（CMake target `agentluo_app`），安装路径为 `/usr/bin/agentluo-cpp`。

---

## 目录

- [设计原则与核心特性](#设计原则与核心特性)
- [系统架构](#系统架构)
- [目录结构与模块清单](#目录结构与模块清单)
- [通信协议与能力边界](#通信协议与能力边界)
- [环境与依赖](#环境与依赖)
- [快速构建与形态裁剪](#快速构建与形态裁剪)
- [配置、命令行与环境变量](#配置命令行与环境变量)
- [模块化 UI 微内核与渲染层](#模块化-ui-微内核与渲染层)
- [测试、离屏截图与验证脚本](#测试离屏截图与验证脚本)
- [打包与 systemd 部署](#打包与-systemd-部署)
- [文档索引](#文档索引)
- [验证状态与许可边界](#验证状态与许可边界)

---

## 设计原则与核心特性

- **零第三方依赖微内核**：`src/kernel/`（`libagentluo_kernel`）仅依赖 C++20 标准库与 POSIX 平台设施，通过 `AGENTLUO_KERNEL_ONLY=ON` 可独立构建与导出；提供 `ModuleManager`、同步类型化 `EventBus`、`ServiceRegistry`、受控 `OwnerDispatcher` 与 ABI v5 指纹门禁。
- **随装随卸与按需编译隔离**：
  - 全部 23 个生产业务模块由 [cmake/ModuleRegistry.cmake](cmake/ModuleRegistry.cmake) 统一登记，禁用任意模块时**不探测、不链接**其系统依赖（无屏构建绝不拉入 SDL2/EGL/GLES/ImGui/Live2D；纯 PCM 构建不强绑 SQLite 或 FFmpeg；无触控设备可独立关闭 `ENABLE_MOD_INPUT_TOUCH`）。
  - 同时支持 **`AGENTLUO_DYNAMIC_MODULES=ON`**（`.so` 动态热加载/卸载/重载/同服务热替换，宿主 `DT_NEEDED` 不直接链接 `libmod_*.so`）与 **`OFF`**（极简设备静态单文件）。
- **四种核心运行形态**：
  1. **极简纯 PCM 无屏（`minimal-pcm-speaker`）**：内存同步（`sync_memory`）+ 16 kHz 单声道 PCM 通话/播放，零 SQLite、零 FFmpeg、零图形栈。
  2. **无屏语音 / 无头服务（`headless` / `headless-speaker` / `voice-headless`）**：SQLite 持久化、全双工通话与可选 FFmpeg 编解码/历史回放，零图形栈。
  3. **带屏语音伴侣（`tspi3m-voice`）**：`voice` 语音优先舞台布局、零按钮导航、未登录展示 29×29 内存点阵配对二维码与 6 位轮换码、Live2D 交互与息屏降频/背光控制。
  4. **完整桌面 / 开发形态（`tspi3m-dev` / `tspi3m-release` / `*-desktop`）**：`rail` 侧边抽屉布局、日夜双主题、独立可热插拔维护面板（`mod_debug_panel`）与完整开发调试工具。
- **完整跨端业务能力**：
  - **认证与配网**：RSA-OAEP-SHA256 密码加密、协议条款门控、单飞 Token 刷新、AES-256-GCM 凭据加密落盘（`0600` 原子写入）；局域网 HTTP 配网（6 位轮换配对码、29×29 内存点阵 + SVG 二维码、仅驻内存会话令牌）。
  - **消息对话与同步**：`/chat_ws` 收发文本/图片/语音消息与 TTS 分片播放；共享同步核心 `src/sync_core/` 对齐 Godot 端消息同步与对账语义，透出消息时间戳、`sending`/`sent`/`failed` 状态与无重复重试。
  - **全双工语音通话**：`/call_ws`（`call.v1`）15 字节二进制 PCM16 帧协议、采集与播放通道分离、序号重排、ACK/NACK、静音与打断（barge-in）。
  - **跨端能力与设备运维**：动态与评论/未读（`dynamics`）、偏好同步（`preferences`）、头像缓存（`avatars`）、数据导入导出（`data_transfer`）、BYOK 远程 LLM 客户端（`client_llm`）、历史语音回放（`audio_replay`）、本地草稿/快捷提示（`local_ux`）、Unix Socket NDJSON 网关（`local_ipc`）、脱敏诊断与日志环（`diagnostics`）、`/proc` 与 `/sys` 设备健康采样（`device_health`）。

---

## 系统架构

```text
                       ┌──────────────────────────────────┐
                       │           agentluo-cpp           │
                       │  src/runtime/ (Owner / Signals)  │
                       └────────────────┬─────────────────┘
                                        │ loads profile & runtime paths
                       ┌────────────────▼─────────────────┐
                       │      libagentluo_kernel (v5)     │
                       │ ModuleManager / EventBus / Reg   │
                       │  (Zero Third-Party Dependencies) │
                       └───────┬──────────────────┬───────┘
                               │                  │
         ┌─────────────────────┼──────────────────┼─────────────────────┐
         ▼                     ▼                  ▼                     ▼
  ┌─────────────┐       ┌─────────────┐    ┌─────────────┐       ┌─────────────┐
  │  Core/Sync  │       │  Chat/Call  │    │    Audio    │       │  UI/Live2D  │
  │ auth, sync_ │       │ chat_ws,    │    │ audio,      │       │ display_sdl2│
  │ sqlite/mem, │       │ call,       │    │ codec_ffmpeg│       │ input_touch,│
  │ pairing, ...│       │ dynamics,...│    │ audio_replay│       │ live2d, ui_*│
  └─────────────┘       └─────────────┘    └─────────────┘       └─────────────┘
```

- **单 Owner 主线程**：`src/runtime/` 负责加载 Profile、驱动 `tick_all()` 与 `OwnerDispatcher` 队列任务；独立信号线程阻塞等待 `SIGINT`/`SIGTERM` 触发有序卸载。
- **异步工作隔离**：业务模块通过 `src/support/` 中的 `ServiceExecutor` 运行独立工作线程，避免阻塞主循环与网络回调；UI 与本机控制面统一通过 `IKernelControlService` 与 `IUiActionService` 通信，不直接接触 `ModuleManager`。
- **自适应帧率与待机**：基准帧间隔 `16 ms`，`display_sdl2` 在空闲后自动降频并支持 sysfs 背光控制与触控唤醒。
- **渲染图层顺序**：背景层（`z = -100`）→ Live2D 角色层（`z = 10`）→ Dear ImGui UI 覆盖层（最顶层）；布局引擎发布 `StageBoundsEvent`，背景层与 Live2D 共用舞台边界。

---

## 目录结构与模块清单

### 顶层目录

```text
client-cpp/
├─ CMakeLists.txt             # 顶层构建与 FHS 安装规则（core / audio / live2d 分包组件）
├─ CMakePresets.json          # 6 个本地预设 + 18 个发行版预设 + 3 个隐藏基类
├─ cmake/
│  ├─ ModuleRegistry.cmake    # 23 个生产模块的开关、依赖与安装组件单一注册表
│  └─ toolchains/             # ARM64 Linux 交叉编译工具链（aarch64-linux.cmake）
├─ config/
│  ├─ profiles/               # 7 份运行形态装配清单（headless* / minimal-pcm-speaker / voice-headless / tspi3m-*）
│  ├─ ui_layout.json          # 外置布局几何参数、槽位与预设（voice / rail_left / bottom_dock / zen）
│  ├─ ui_themes.json          # 外置日夜双主题 Token（light_tianyi / dark_moonlight）与字体候选
│  └─ ui_plugins/             # 运维声明式 JSON UI 插件部署目录
├─ examples/                  # 样例文件（不默认复制到构建目录、不参与生产安装）
│  ├─ config/dummy-modules.json
│  └─ ui_plugins/example_pomodoro.json
├─ src/
│  ├─ kernel/                 # 零第三方依赖微内核（include/agentluo/kernel/ 与 internal/）
│  ├─ contracts/              # 32 个公共业务服务/事件契约头（公共契约 5.0）
│  ├─ runtime/                # 唯一宿主入口（agentluo-cpp）、CLI/路径解析、主循环与 KernelControlProvider
│  ├─ sync_core/              # sync_sqlite 与 sync_memory 共享的同步、媒体与队列核心
│  ├─ support/                # 共享 HTTP、存储、异步执行器及认证/同步辅助
│  └─ adapters/ixwebsocket/   # IXWebSocket DNS 适配器
├─ modules/                   # 23 个纯生产业务模块（零测试、零 dummy、零脚本）
├─ tests/
│  ├─ CMakeLists.txt          # 集中注册全部 CTest（带 unit/integration/regression/deployment 等标签）
│  ├─ unit/                   # 单元测试与 32 项契约头独立编译探针
│  ├─ integration/            # 功能集成、静态业务 smoke 与 Python Mock Server 自测
│  ├─ regression/modules/     # 16 个模块回归测试
│  ├─ fixtures/               # dummy 测试模块、ABI 拒载夹具与离线 Python Mock Server
│  ├─ support/                # agentluo_test_support 共享测试夹具
│  ├─ cmake/                  # CMake 依赖隔离与安装规则测试
│  └─ scripts/                # 同步与媒体身份回归脚本
├─ tools/
│  ├─ ui_render_shots.cpp     # CPU 离屏截图工具（AGENTLUO_BUILD_TOOLS=ON 构建）
│  └─ run_device_verification.sh # 目标板端验收脚本
├─ packaging/                 # Debian/Ubuntu、Arch PKGBUILD、systemd 单元与 ELF 闭包检查脚本
├─ docs/                      # 架构交接、ABI 规范与 UI 微内核设计文档
└─ third_party/               # 本地第三方依赖（.gitignore 忽略：IXWebSocket、Dear ImGui、可选 Cubism SDK）
```

### 23 个生产业务模块一览

除 `ENABLE_MOD_INPUT_TOUCH` 默认跟随 `ENABLE_MOD_DISPLAY_SDL2` 外，其余 `ENABLE_MOD_*` 在顶层默认 `ON`（由具体 Preset 或 `-D` 按需裁剪）。

| 模块 ID | 开关 / 安装组件 | 提供服务 | 运行期依赖（硬 / 选） | 职责说明 |
|---|---|---|---|---|
| `auth` | `ENABLE_MOD_AUTH` / `core` | `agentluo.auth.v1` | 无 | 登录/自动登录/注册/重置、协议条款门控、单飞 Token 刷新、AES-256-GCM 凭据存储 |
| `sync_sqlite` | `ENABLE_MOD_SYNC_SQLITE` / `core` | `agentluo.sync.v1` | 硬：`auth` | SQLite WAL 历史缓存、媒体缓存/LRU 与待发队列（与 `sync_memory` 运行期互斥） |
| `sync_memory` | `ENABLE_MOD_SYNC_MEMORY` / `core` | `agentluo.sync.v1` | 硬：`auth` | 内存版历史与媒体同步，适用于低配无磁盘形态（与 `sync_sqlite` 互斥） |
| `chat_ws` | `ENABLE_MOD_CHAT_WS` / `core` | `agentluo.chat.v1` | 硬：`auth`, `sync`；选：`audio`, `audio_codec`, `client_llm` | `/chat_ws` 长连接、消息状态/无重复重试、TTS 分片播放与语音上传 |
| `dynamics` | `ENABLE_MOD_DYNAMICS` / `core` | `agentluo.dynamics.v1` | 硬：`auth` | 动态列表、发布、评论与未读管理 |
| `preferences` | `ENABLE_MOD_PREFERENCES` / `core` | `agentluo.preferences.v1` | 硬：`auth` | 服务端用户偏好读取与覆盖（带身份守卫） |
| `avatars` | `ENABLE_MOD_AVATARS` / `core` | `agentluo.avatars.v1` | 硬：`auth` | 头像同步（ETag/304、`X-Avatar-Token`）、上传与本地缓存 |
| `data_transfer` | `ENABLE_MOD_DATA_TRANSFER` / `core` | `agentluo.data_transfer.v1` | 硬：`auth`；选：`sync` | 用户数据流式导出、导入预览/提交、备份下载与重置 |
| `client_llm` | `ENABLE_MOD_CLIENT_LLM` / `core` | `agentluo.client_llm.v1` | 硬：`auth` | BYOK OpenAI 兼容 `/chat/completions` SSE/非流式代理（密钥仅驻内存） |
| `local_ux` | `ENABLE_MOD_LOCAL_UX` / `core` | `agentluo.local_ux.v1` | 选：`sync` | 按账号隔离的本地草稿、阅读锚点、快捷提示词与缓存配额清理 |
| `pairing` | `ENABLE_MOD_PAIRING` / `core` | `agentluo.pairing.v1` | 无 | 局域网 IPv4 明文 HTTP 配网服务（默认端口 `8721`）、6 位轮换码、29×29 内存点阵与 SVG 二维码 |
| `local_ipc` | `ENABLE_MOD_LOCAL_IPC` / `core` | `agentluo.local_ipc.v1` | 选：`kernel_control` | Unix Socket（`0600`）NDJSON RPC（模块热插拔、UI/聊天/通话/动态/Live2D/传感器动作） |
| `diagnostics` | `ENABLE_MOD_DIAGNOSTICS` / `core` | `agentluo.diagnostics.v1` | 选：`auth`, `chat`, `dynamics`, `call`, `device_health`, `kernel_control` | HTTP(S) 连通性探测、脱敏日志环（上限 256 条 / 256 KiB）与 JSONL 导出 |
| `device_health` | `ENABLE_MOD_DEVICE_HEALTH` / `core` | `agentluo.device_health.v1` | 无 | `/proc` 与 `/sys` 资源/温度/网卡/ALSA/光感与电源采样及预算告警 |
| `audio` | `ENABLE_MOD_AUDIO` / `audio` | `agentluo.audio.v1` | 无 | ALSA / `virtual` PCM16 采集、播放、录音、线性重采样与口型 RMS |
| `codec_ffmpeg` | `ENABLE_MOD_CODEC_FFMPEG` / `audio` | `agentluo.audio_codec.v1`, `agentluo.streaming_audio_decoder.v1` | 无 | PCM16 → AAC-LC/M4A 编码与流式音频解码/重采样（FFmpeg 5.1+） |
| `call` | `ENABLE_MOD_CALL` / `audio` | `agentluo.call.v1` | 硬：`auth`, `audio`；选：`chat` | `/call_ws` 全双工通话（`call.v1`）、15 字节二进制 PCM 帧、重排、打断与恢复 |
| `audio_replay` | `ENABLE_MOD_AUDIO_REPLAY` / `audio` | `agentluo.audio_replay.v1` | 硬：`audio`, `sync`, `streaming_audio_decoder` | 历史语音/TTS 回放（暂停/倍速/音量控制、实时音频自动抢占） |
| `display_sdl2` | `ENABLE_MOD_DISPLAY_SDL2` / `live2d` | `agentluo.display_host.v1`, `agentluo.render_overlay.v1`, `agentluo.display_input_router.v1` | 无 | SDL2 + EGL/GLES 3.2 窗口与上下文宿主、叠加层管理、输入路由、空闲降频与 sysfs 背光控制 |
| `input_touch` | `ENABLE_MOD_INPUT_TOUCH` / `live2d` | 复用 `display_input_router` | 硬：`display_input_router` | 独立多指触控模块（零 SDL 链接依赖），维护 `touch_id`/`finger_id`、压力与坐标路由 |
| `live2d` | `ENABLE_MOD_LIVE2D` / `live2d` | `agentluo.live2d.v1` | 硬：`display_host`；选：`chat`, `audio` | Cubism 5 Core C API 角色渲染、命中检测、表情与口型联动（缺 SDK 时显式降级 Stub） |
| `ui_shell` | `ENABLE_MOD_UI_SHELL` / `live2d` | `agentluo.ui_shell.v1`, `agentluo.ui_action.v1` | 硬：`render_overlay`；选：多项业务服务 | Dear ImGui 模块化 UI 微内核、14 个内置插件、JSON Schema 插件、日夜主题与 `rail`/`voice` 布局 |
| `debug_panel` | `ENABLE_MOD_DEBUG_PANEL` / `live2d` | 注册 `builtin.kernel_mgr` 插件 | 硬：`ui_shell`；选：`kernel_control` | 独立维护与模块管理面板（零 SDL/ImGui/GL 链接依赖），默认锁定、可独立热插拔 |

---

## 通信协议与能力边界

客户端通过 4 类通道与外部交互：

1. **HTTP(S)（libcurl）**：认证（`/auth/*`）、历史与媒体同步（`/history*`、`/media/*`）、动态、偏好、头像、数据导入导出、通话能力探测及客户端 LLM（SSE），支持 401 单次自动刷新 `message_token` 重放。
2. **WebSocket / WSS（IXWebSocket）**：
   - `/chat_ws`：文本（≤ 20,000 字符）、图片（≤ 6 MiB）、语音（M4A ≤ 1 MiB，最多 32 片 × 48 KiB）、服务端 `agent_message` 下行（首包 RIFF/WAVE PCM16，后续裸 PCM16 追加）。
   - `/call_ws`：JSON 控制帧（`protocol="call.v1"`）与 15 字节二进制头 PCM16 帧（上行 `16 kHz / 1ch`，下行 `24 kHz / 1ch`，接收重排窗口 256）。
3. **Unix Domain Socket（`local_ipc`）**：每行一个 JSON（NDJSON），权限 `0600`，依赖文件系统权限隔离。
4. **局域网 HTTP 配网（`pairing`）**：仅限 IPv4 回环或私有网段，明文 HTTP，内置 `Host`/`Origin`/`Sec-Fetch-Site` 校验、频率限制与仅驻内存会话令牌。

> **音频能力边界**：客户端**不包含**本地 ASR、本地 TTS 合成、AEC、AGC、VAD、Opus 或 WebRTC/jitter buffer；语音识别与合成由服务端负责，客户端承担 PCM16 采集/播放、WAV 解析与可选 FFmpeg AAC-LC/M4A 编解码。

---

## 环境与依赖

### 基础工具链
- **编译器**：GCC ≥ 10（或支持 C++20 的 Clang）
- **构建工具**：CMake ≥ 3.21、Ninja、`pkg-config`

### 系统依赖（按模块按需安装）

**Debian 12 / Ubuntu 22.04 & 24.04 LTS：**

```bash
# 核心构建与测试依赖
sudo apt-get update && sudo apt-get install -y \
  build-essential cmake ninja-build pkg-config \
  libcurl4-openssl-dev libssl-dev libsqlite3-dev nlohmann-json3-dev zlib1g-dev \
  libgtest-dev python3 python3-aiohttp python3-cryptography

# 音频与编解码模块依赖（audio / codec_ffmpeg）
sudo apt-get install -y \
  libasound2-dev libavcodec-dev libavformat-dev libavutil-dev libswresample-dev

# 显示、UI 与 Live2D 模块依赖（display_sdl2 / live2d / ui_shell）
sudo apt-get install -y \
  libsdl2-dev libegl-dev libgles-dev libpng-dev
```

**Arch Linux / Arch Linux ARM（ALARM）：**

```bash
# 核心 + 音频 + 显示与测试依赖（可按需删减）
sudo pacman -S --needed \
  base-devel cmake ninja pkgconf \
  curl openssl sqlite nlohmann-json zlib gtest \
  alsa-lib ffmpeg sdl2 libglvnd libpng \
  python python-aiohttp python-cryptography
```

- **Ubuntu 22.04 说明**：已适配 `libcurl >= 7.81` 与 `SDL2 >= 2.0.20`；若需启用 `codec_ffmpeg`，需另行提供 FFmpeg 5.1+（`libavcodec >= 59`、`libavformat >= 59`、`libavutil >= 57`、`libswresample >= 4`，支持 `swr_alloc_set_opts2` 与 `AVChannelLayout`）。不启用 `codec_ffmpeg` 时无此限制。
- **第三方源码目录（`third_party/`，已 `.gitignore`）**：
  - `third_party/IXWebSocket`（测试版本 `13.0.0`，BSD-3-Clause）
  - `third_party/imgui`（测试版本 `1.93.2 WIP`，MIT）
  - `third_party/CubismSdkForNative`（可选，Cubism 5 Native SDK，SDK 本体不入开源库；缺失时 `live2d` 自动降级为显式 Stub 着色器）

---

## 快速构建与形态裁剪

### 1. 本机构建与诊断

```bash
# 全功能开发形态（Debug，动态模块，测试开启）
cmake --preset tspi3m-dev
cmake --build --preset tspi3m-dev --parallel 4

# 查看已加载模块 / 运行完整诊断
./build/tspi3m-dev/agentluo-cpp --list-and-exit
./build/tspi3m-dev/agentluo-cpp --diagnose
```

> **提示**：`--diagnose` 会加载当前 Profile 中全部启用模块并打印路径、模块状态与 `DeviceHealth` 快照后退出；任一模块加载失败将返回退出码 `1`。

### 2. 可用 CMake Presets

[CMakePresets.json](CMakePresets.json) 提供 6 个本地预设、18 个发行版预设与 3 个隐藏基类：

| Preset 名称 | 构建分层 | 默认 Profile | 说明 |
|---|---|---|---|
| `tspi3m-dev` | `desktop` | `tspi3m-dev.json` | Debug，全 23 模块，测试开启 |
| `tspi3m-release` | `desktop` | `tspi3m-release.json` | Release，全 23 模块（含 `ui_shell`），无边框窗口 |
| `tspi3m-voice` | `desktop` | `tspi3m-voice.json` | 带屏语音伴侣（默认 `voice` 布局、配对二维码与语音舞台） |
| `voice-headless` | `audio` | `voice-headless.json` | 无屏完整语音服务（17 个非图形业务模块，零图形栈） |
| `headless-speaker` | `audio` | `headless-speaker.json` | 无屏音箱（10 个模块，SQLite + ALSA + 通话，无 FFmpeg/图形） |
| `minimal-pcm-speaker` | `minimal-pcm` | `minimal-pcm-speaker.json` | 极简内存态（9 个模块，`sync_memory` + 16 kHz 单声道 PCM，零 SQLite/FFmpeg/图形） |
| `{debian,ubuntu,arch}-x86_64-{headless,audio,desktop}` | 对应分层 | `headless` / `headless-speaker` / `tspi3m-dev` | x86_64 发行版预设（9 个，测试默认关闭） |
| `{debian,ubuntu,arch}-arm64-{headless,audio,desktop}` | 对应分层 | `headless` / `headless-speaker` / `tspi3m-release` | ARM64 发行版预设（9 个，测试默认关闭） |

发行版预设默认 `AGENTLUO_BUILD_TESTS=OFF`，如需编译测试可显式开启：

```bash
cmake --preset debian-arm64-audio -DAGENTLUO_BUILD_TESTS=ON
cmake --build --preset debian-arm64-audio --parallel 4
```

### 3. ARM64 交叉编译（Debian / Ubuntu / Arch）

`cmake/toolchains/aarch64-linux.cmake` 要求 `AGENTLUO_SYSROOT` 指向**完整的目标架构 Linux rootfs**（工具链会显式拒绝仅含交叉编译器的 GCC 支持目录，防止误混宿主头文件与库）：

```bash
export AGENTLUO_SYSROOT=/path/to/target-arm64-rootfs
cmake --preset debian-arm64-audio -B build/debian-arm64-audio-cross \
  -DCMAKE_TOOLCHAIN_FILE=cmake/toolchains/aarch64-linux.cmake \
  -DAGENTLUO_SYSROOT="$AGENTLUO_SYSROOT"
cmake --build build/debian-arm64-audio-cross --parallel 4
```

### 4. 关键 CMake 选项

| 选项 | 默认值 | 说明 |
|---|---|---|
| `AGENTLUO_DYNAMIC_MODULES` | `ON` | `ON` 生成 `.so` 动态热插拔；`OFF` 静态链接为单文件可执行程序 |
| `AGENTLUO_KERNEL_ONLY` | `OFF` | 仅构建并导出零第三方依赖内核 `libagentluo_kernel` |
| `AGENTLUO_BUILD_TESTS` | `OFF` | 启用 CTest、GoogleTest、模块回归与测试夹具（6 个本地预设显式为 `ON`） |
| `AGENTLUO_BUILD_TOOLS` | `OFF` | 构建 CPU 离屏截图工具 `ui_render_shots`（需启用 `ENABLE_MOD_UI_SHELL`） |
| `AGENTLUO_BUILD_EXAMPLES` | `OFF` | 构建示例/测试用 dummy 模块夹具 |
| `AGENTLUO_REQUIRE_CUBISM` | `OFF` | 启用 `live2d` 时强制要求匹配的 Cubism 5 SDK/Core，缺失即中止配置 |
| `AGENTLUO_CUBISM_SDK_DIR` | `third_party/CubismSdkForNative` | 指定 Cubism Native SDK 根目录 |
| `AGENTLUO_DEFAULT_PROFILE` | `config/profiles/tspi3m-dev.json` | 编译期默认 Profile 路径 |
| `AGENTLUO_EXPECT_PROCESSOR` | 空 | 校验目标架构（`x86_64` / `arm64`），不匹配时中止配置 |
| `ENABLE_MOD_<NAME>` | 见注册表 | 23 个模块的独立构建开关，由 `cmake/ModuleRegistry.cmake` 校验硬依赖 |

---

## 配置、命令行与环境变量

### 命令行参数

`agentluo-cpp` 支持以下参数（不提供 `--help` 或 `--version`）：

| 参数 | 说明 |
|---|---|
| `--config <path>` | 直接指定 Profile JSON 文件（优先级最高，相对路径按当前工作目录解析） |
| `--profile <name\|path>` | 指定 Profile 名称或路径（裸名自动补 `.json` 并在配置目录查找） |
| `--module-dir <dir>` | 指定动态模块 `.so` 搜索目录 |
| `--data-dir <dir>` | 指定持久化数据目录（凭据、SQLite DB、本地草稿等） |
| `--cache-dir <dir>` | 指定媒体与头像缓存目录 |
| `--ca-file <path>` | 指定自定义 TLS CA 证书文件路径 |
| `--runtime-dir <dir>` | 指定运行时目录（默认 `local_ipc` socket 位于其下） |
| `--diagnose` | 加载 Profile 中全部模块并输出系统/路径/模块/设备健康快照后退出 |
| `--list-and-exit` | 加载并打印已加载模块列表后退出 |

### 环境变量与优先级

- **Profile 优先级**：`--config` > `--profile` > `AGENTLUO_PROFILE` > 编译期默认 `AGENTLUO_DEFAULT_PROFILE`
- **路径覆盖优先级**：CLI 参数 > 环境变量 > Profile 配置 > 内置默认（`$HOME/.local/share/agentluo-cpp` 等）
- **常用环境变量**：`AGENTLUO_PROFILE`、`AGENTLUO_CONFIG_DIR`、`AGENTLUO_DATA_DIR`、`AGENTLUO_CACHE_DIR`、`AGENTLUO_RUNTIME_DIR`、`AGENTLUO_MODULE_DIR`、`AGENTLUO_SOCKET_PATH`、`AGENTLUO_SERVER_URL`、`AGENTLUO_CA_FILE`。

> **配置注意事项**：
> 1. CMake 在 configure 阶段会将 `config/` 复制到构建目录，并按当前构建选项改写构建目录副本（根据 `ENABLE_MOD_CODEC_FFMPEG` 改写 `headless-speaker.json`，根据 `ENABLE_MOD_DEBUG_PANEL` / `ENABLE_MOD_INPUT_TOUCH` 关闭对应 profile 副本中的禁用项）；修改源码 `config/` 后需重新 configure。
> 2. `tspi3m-{dev,release,voice}.json` 与 `voice-headless.json` 的默认 `auth.server_url` 指向远端示例地址，`headless*.json` / `minimal-pcm-speaker.json` 指向 `http://127.0.0.1:18765`；联调或部署时建议通过 `AGENTLUO_SERVER_URL` 显式指定。

---

## 模块化 UI 微内核与渲染层

- **渲染与输入分层**：`mod_display_sdl2`（SDL2 + EGL + OpenGL ES 3.2，保留 `DisplayBackendType::DrmGbm` 枚举占位，暂未实现 DRM/FB 后端）+ `mod_input_touch`（可选多指触控路由，透传 `finger_id`/`touch_id`/`pressure`）+ `mod_live2d`（Cubism 5 Core C API 或显式 Stub）+ `mod_ui_shell`（Dear ImGui 微内核）+ `mod_debug_panel`（独立维护面板）。
- **插件化微内核与显隐解耦**：
  - `IUiShellService` 定义插件注册/注销、布局、主题、排序与 7 类槽位（`HudLeft`、`HudRight`、`DockDrawer`、`DockOverlay`、`Overlay`、`Modal`、`StageWidget`），内置 14 个 UI 插件；`mod_debug_panel` 独立注册 `builtin.kernel_mgr`（默认锁定，可单独启停/热重载而不中断 `ui_shell`）。
  - 后端模块运行与 UI 显隐完全解耦：隐藏任意插件 UI 不停止其后端 `.so` 服务；卸载后端模块时自动隐藏依赖该模块的 UI 插件。
  - `IUiActionService` 提供异步 `submit(action, args)` 与同步 `snapshot()`，供 UI、本机 `local_ipc` 与集成测试共用。
- **零硬编码主题与双布局**：
  - `config/ui_themes.json` 外置 **天依蓝（`light_tianyi`，日间底色 `#f1f8fc`）** 与 **月光紫（`dark_moonlight`）** 双主题配色、舞台渐变/星点令牌与字号间距，支持光感阈值自动切换（默认 `80 lux`）。
  - `config/ui_layout.json` 外置停靠边、抽屉比例、舞台避让与 4 套预设（`voice`、`rail_left`、`bottom_dock`、`zen`）。`tspi3m-voice` 默认激活 `voice` 预设：隐藏导航 Dock、按横竖屏自适应停靠、保障舞台占比，未登录时直接渲染 `mod_pairing` 生成的 29×29 可扫描二维码、短地址与 6 位轮换码。
- **零编译声明式 JSON 插件**：
  - 运行时自动扫描 `config_dir/ui_plugins/`（含 `profiles/` 父目录的 `ui_plugins/`）与 `data_dir/ui_plugins/`，通过 `UiPluginActionEvent` 与动作路由接通交互。
  - 样例位于 [examples/ui_plugins/example_pomodoro.json](examples/ui_plugins/example_pomodoro.json)（默认不复制、不安装）；启用时复制到用户数据目录即可：
    ```bash
    mkdir -p "$HOME/.local/share/agentluo-cpp/ui_plugins"
    cp -n examples/ui_plugins/example_pomodoro.json "$HOME/.local/share/agentluo-cpp/ui_plugins/"
    ```
  - 运维也可将自定义 JSON 放入 `config/ui_plugins/`，随 `live2d` 组件安装到 `<prefix>/share/agentluo/ui_plugins/`。

---

## 测试、离屏截图与验证脚本

### 1. 运行 CTest 与 Python 套件

测试由 [tests/CMakeLists.txt](tests/CMakeLists.txt) 集中注册，支持按 `unit`、`integration`、`regression`、`deployment`、`dynamic`、`static`、`pcm`、`audio`、`display`、`ui` 标签筛选。动态全功能 `tspi3m-dev` 注册 **53 项 CTest**（含 16 项模块回归、IX DNS 回归、Mock 协议、部署契约与 ELF 闭包测试）。

```bash
# 查看注册的全部测试项
ctest --test-dir build/tspi3m-dev -N

# 运行全量 CTest
ctest --preset tspi3m-dev --output-on-failure -j4

# 按标签运行模块回归或 UI/显示测试
ctest --test-dir build/tspi3m-dev -L regression --output-on-failure
ctest --test-dir build/tspi3m-dev -L 'ui|display' --output-on-failure

# 静态单文件模式：业务工厂注册与生命周期 smoke test
cmake -S . -B build/static-smoke -G Ninja -DAGENTLUO_DYNAMIC_MODULES=OFF -DAGENTLUO_BUILD_TESTS=ON
cmake --build build/static-smoke --target test_static_profile_smoke --parallel 4
ctest --test-dir build/static-smoke -R '^static_profile_smoke$' --no-tests=error --output-on-failure

# 单独运行 Python 打包/ELF 闭包单测与 Mock Server 自测
python3 -m unittest discover -s packaging/ci -p 'test_*.py' -v
python3 -m unittest discover -s tests/integration/mock_server -p test_mock_server.py -v
```

### 2. 离线 Mock Server

[tests/fixtures/mock_server/mock_agentluo_server.py](tests/fixtures/mock_server/mock_agentluo_server.py) 提供完整内存 HTTP + WebSocket 模拟后端（预置账号 `dev` / `password`）：

```bash
python3 tests/fixtures/mock_server/mock_agentluo_server.py --host 127.0.0.1 --port 18765

# 另开终端连接 Mock 服务
AGENTLUO_SERVER_URL=http://127.0.0.1:18765 \
  ./build/tspi3m-dev/agentluo-cpp --profile config/profiles/tspi3m-dev.json
```

### 3. CPU 离屏 UI 截图工具

[tools/ui_render_shots.cpp](tools/ui_render_shots.cpp) 纯 CPU 光栅化 ImGui 绘制命令，输出 10 组横/竖屏、日/夜主题、配对二维码、聊天与维护面板场景的 PPM 截图（无需 GPU 或显示服务）：

```bash
cmake --preset tspi3m-dev -DAGENTLUO_BUILD_TOOLS=ON
cmake --build --preset tspi3m-dev --target ui_render_shots
./build/tspi3m-dev/ui_render_shots build/tspi3m-dev/shots
```

### 4. 板端与矩阵验证脚本

```bash
# 目标板端完整验收（需先以 AGENTLUO_BUILD_TESTS=ON 构建）
bash tools/run_device_verification.sh tspi3m-dev device-verification.log

# 原生 Linux 构建 + 分包临时安装 + ELF 闭包 + ldd + --diagnose 矩阵校验
bash packaging/ci/verify_matrix.sh arch-x86_64-headless -DAGENTLUO_BUILD_TESTS=ON
```

---

## 打包与 systemd 部署

Debian/Ubuntu 与 Arch Linux 均一次完整构建后通过 CMake `COMPONENT` 拆分为 3 个安装包：

| 包名 | 包含内容 | 依赖关系 |
|---|---|---|
| `agentluo-cpp-core` | `agentluo-cpp`、零第三方依赖内核、核心业务模块、Profiles、系统 systemd 单元 | 独立运行（默认 Headless） |
| `agentluo-cpp-audio` | `audio`、`call`、`codec_ffmpeg`、`audio_replay`、`agentluo-voice.service` | 精确依赖同版本 `core` |
| `agentluo-cpp-live2d` | `display_sdl2`、`input_touch`、`live2d`、`ui_shell`、`debug_panel`、`agentluo-voice-session.service` | 精确依赖同版本 `core` + `audio` |

分包与组件安装校验调用 [packaging/ci/verify_elf_closure.py](packaging/ci/verify_elf_closure.py)，通过 `--build-cache` 读取 `AGENTLUO_BUILD_TIER`，静态分析直接及间接 `DT_NEEDED`：宿主禁止直接链接任何 `libmod_*.so`，`minimal-pcm` 禁止 SQLite/FFmpeg/图形库，`headless` 禁止 ALSA/FFmpeg/图形库，`voice-headless` 归入 `audio` 层。

### Debian / Ubuntu 打包

先按 [packaging/debian/README.md](packaging/debian/README.md) 准备根目录 `debian/`，然后执行：

```bash
# 完整打包（含测试与 ELF 闭包检查）；跳过测试可附加 DEB_BUILD_OPTIONS=nocheck DEB_BUILD_PROFILES=nocheck
dpkg-buildpackage -us -uc -b
```

Arch / ALARM 打包方式见 [packaging/arch/PKGBUILD](packaging/arch/PKGBUILD) 与 [packaging/debian/README.md](packaging/debian/README.md#arch-与许可边界)。

### systemd 服务管理

安装包默认**不自动启用或启动**服务。Debian/Ubuntu 由 `core` 包的 `postinst` 创建 `agentluo` 系统账号与 `0750` 目录；Arch/ALARM 提供 `sysusers`/`tmpfiles` 规则。详细平台差异、权限与切换步骤见[语音部署指南](packaging/systemd/voice-deployment.md)。

```bash
# 启用默认无屏服务（/usr/share/agentluo/profiles/headless.json）
sudo systemctl enable --now agentluo

# 或启用无屏、系统级语音服务（使用 voice-headless.json，仅附加 audio 组）
sudo systemctl enable --now agentluo-voice
```

带屏语音模式使用登录用户的 `agentluo-voice-session.service`（`tspi3m-voice.json`），不与上述系统级服务并行运行。需修改服务地址或 CA 时编辑 `/etc/agentluo/agentluo.env` 后重启；需切换系统级服务的 Profile 时通过 `sudo systemctl edit agentluo` 覆盖 `ExecStart`（CLI `--profile` 优先级高于 `AGENTLUO_PROFILE`）。

---

## 文档索引

| 文档 | 说明 |
|---|---|
| [docs/HANDOFF.md](docs/HANDOFF.md) | 架构总览、裁剪边界、构建矩阵与目标板验收指南 |
| [docs/ABI-COMPATIBILITY.md](docs/ABI-COMPATIBILITY.md) | 模块 ABI v5、公共契约 5.0 指纹门禁与运行时不变量 |
| [docs/UI_MODULAR_DESIGN.md](docs/UI_MODULAR_DESIGN.md) | UI 微内核契约、带屏语音交互规格、主题布局与插件扩展 |
| [packaging/debian/README.md](packaging/debian/README.md) | Debian/Ubuntu 与 Arch 分包构建、ELF 闭包与 systemd 指南 |
| [packaging/systemd/voice-deployment.md](packaging/systemd/voice-deployment.md) | 无屏/带屏语音服务的 systemd 部署与故障恢复手册 |

---

## 验证状态与许可边界

- **WSL（Arch Linux x86_64）矩阵验证状态**：
  - `AGENTLUO_KERNEL_ONLY=ON` 零第三方依赖内核校验通过；
  - `tspi3m-dev` 动态构建 + **53/53 CTest** + 10 场景 CPU 截图（含 ZXing 二维码实测解码）通过；
  - `tspi3m-dev` 静态构建 + `static_profile_smoke`（1/1）+ **39/39 静态 CTest** 通过；
  - `tspi3m-voice`（53/53 CTest）、`tspi3m-release`、`minimal-pcm-speaker`（动/静态 + ELF 闭包）、`headless-speaker`、`arch-x86_64-headless`、`voice-headless`（ELF 闭包）及 `ENABLE_MOD_INPUT_TOUCH=ON/OFF` 均已验证通过；
  - `packaging/ci` Python 单测 **42/42** 与 Mock Server 单测 **7/7** 全部通过。
  - **尚待目标环境实测项**：Debian 12 / Ubuntu 22.04 & 24.04 原生构建、ARM64 真机（RK3576）实测、真实 GLES/触控屏/背光/ALSA 硬件效果、缺 Cubism SDK 的独立构建，以及对接生产服务端联调。
- **凭据加密说明**：`credentials.enc` 使用由 `/etc/machine-id` 派生的 AES-256-GCM 密钥（缺少 `/etc/machine-id` 时回退至固定盐值），并非硬件安全模块（TPM/TEE）绑定。
- **许可边界**：本源码仓库**未声明项目级统一再分发许可证**（详见 [packaging/debian/copyright](packaging/debian/copyright)）。第三方依赖分别受各自许可约束（`IXWebSocket` 为 BSD-3-Clause，`Dear ImGui` 为 MIT；`Live2D Cubism 5 Native SDK` 本体不包含在开源仓库内，需开发者自行遵循 Live2D 官方许可并准备合法 SDK 与模型资产）。
