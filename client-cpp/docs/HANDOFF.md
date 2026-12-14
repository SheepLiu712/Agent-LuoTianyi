# AgentLuo Client C++ 工程交接与验收指南

**源码版本 `0.1.0`** · **模块 ABI `5`** · **公共契约 `5.0`**

本文汇总 `client-cpp` 的当前架构真相、模块裁剪与资源边界、跨发行版/跨架构构建矩阵，以及目标板端验收步骤。

<a id="phase7-batch1-4"></a>

---

## 1. 架构分层与运行时路径

全仓生产模块统一在 [cmake/ModuleRegistry.cmake](../cmake/ModuleRegistry.cmake) 中声明（共 23 个，全部位于 `modules/mod_*`）。代码严格分层：

- **`src/kernel/`**：零第三方依赖微内核（`libagentluo_kernel`），仅依赖 C++20 标准库与 POSIX 平台设施；支持 `AGENTLUO_KERNEL_ONLY=ON` 独立构建。
- **`src/contracts/`**：32 个拆分后的公共契约头文件（公共契约 `5.0`），解耦服务定义、事件结构与 JSON 序列化。
- **`src/runtime/`**：唯一宿主可执行程序 `agentluo-cpp`（target `agentluo_app`）、CLI/环境变量/Profile 解析、POSIX 信号主循环与 `KernelControlProvider`。
- **`src/sync_core/`**：`mod_sync_sqlite` 与 `mod_sync_memory` 共享的历史同步、对账、媒体策略与待发队列核心实现（对齐 Godot 端同步语义）。
- **`src/support/`**：共享异步执行器（`ServiceExecutor`）、HTTP 客户端/流下载、原子文件写入与认证/同步辅助。
- **`src/adapters/ixwebsocket/`**：IXWebSocket DNS 适配层。

### ABI 门禁与路径解析

- 动态业务模块通过 `AGENTLUO_EXPORT_CONTRACT_MODULE` 导出 `agentluo_module_api_version()`、`agentluo_module_abi_fingerprint()`、`agentluo_contracts_abi_fingerprint()`、`agentluo_create_module()`、`agentluo_destroy_module(IModule*)`。加载器先核对 ABI 版本与内核布局指纹，再调用宿主注入的契约指纹校验器，最后在工厂创建后核对 manifest ID/API（详见 [ABI-COMPATIBILITY.md](ABI-COMPATIBILITY.md)）。
- 宿主在 Linux 上通过 `/proc/self/exe` 定位自身，不依赖当前工作目录或 `PATH`，自动回退查找开发目录、安装前缀 `lib`/`share`（含 `lib/<triplet>`）与编译期路径。
- **配置优先级**：
  - Profile：`--config` > `--profile` > `AGENTLUO_PROFILE` > 编译期 `AGENTLUO_DEFAULT_PROFILE`
  - 目录路径：CLI 参数 > 环境变量 > Profile 配置 > 模块配置 > 内置默认（`$HOME/.local/share/agentluo-cpp`、`.cache/agentluo-cpp`、`.local/run/agentluo-cpp`）
  - 服务端地址：`AGENTLUO_SERVER_URL` 强制覆盖 `auth.server_url`；`profile_path` 仅注入 `diagnostics`。
  - Unix Socket：`AGENTLUO_SOCKET_PATH` / Profile 覆盖 > 模块配置 > `<runtime_dir>/agentluo.sock` > `/tmp/agentluo-cpp.sock`。
- 共享原子写入在缺少 `HOME` 且未显式指定数据目录时直接报错；写入时先建父目录、临时文件设 `0600`、落盘 `fsync`、重命名后再同步父目录。服务账号部署须确保对数据/缓存/运行目录具备写权限。

---

## 2. 存储预算、音频与编解码边界

`mod_sync_sqlite` 与 `mod_sync_memory` 实现同一 `agentluo.sync.v1` 服务（硬依赖 `auth`），运行期互斥且支持热替换：

| 同步后端 | 默认配额与保护策略 |
| --- | --- |
| `sync_memory` | 默认 2,000 条消息 / 16 MiB 媒体（`minimal-pcm-speaker` 缩至 128 条 / 2 MiB）；覆盖区间无洞且代际已知时零网络分页读取；保护未确认 `pending` 与 `assistant_tts`；epoch 重置保留 pending/TTS，不主动拉取 TTS |
| `sync_sqlite` | 默认 512 MiB 总配额、历史与已确认回执各 2,000 条、裁剪批次 128；容量统计计入 DB/WAL/SHM、已登记媒体与孤儿文件；按孤儿 → `image`/`user_audio` LRU → checkpoint/VACUUM → 历史与回执的顺序裁剪，保护 pending/TTS |

- **内存与磁盘语义**：`sync_memory` 的媒体字节仍驻留内存，物化到磁盘的临时文件不减少常驻内存；`sync_sqlite` 验收应在写入、checkpoint 与裁剪后结合 WAL/SHM 一并核对总量。
- **音频与编解码解耦**：
  - `mod_audio` 仅依赖 ALSA（支持 `virtual` 测试后端），提供 PCM16 采集/播放、分数相位线性重采样、WAV 解析与通话流式通道，**不链接 FFmpeg**；播放队列上限 8,192 块，单块与累计上限 32 MiB，录音上限 32 MiB。
  - `mod_codec_ffmpeg` 独立提供 `agentluo.audio_codec.v1` 与 `agentluo.streaming_audio_decoder.v1`（AAC-LC 44.1 kHz 单声道 64 kbps MP4，编码输入上限 64 MiB / 120 秒，解码仅允许 `file` 协议）。未安装或禁用该模块时，请求 AAC 编码返回明确错误 `audio codec service unavailable: agentluo.audio_codec.v1`。
  - 虚拟音频测试仅验证转换逻辑与回调约定，不能替代真实声卡的参数协商、时延与断音恢复测试。

---

## 3. 显示、触控、Live2D 与设备健康边界

- **显示与触控分离**：
  - `mod_display_sdl2` 独占 SDL2/EGL/GLES 3.2 窗口与上下文，负责主线程 tick、空闲帧率节流与 sysfs 背光控制；渲染层按 `z` 升序绘制、输入按优先级降序分发、覆盖层最后绘制；`headless_test` 模式不创建真实窗口/上下文。
  - `mod_input_touch` 为独立可选模块（`ENABLE_MOD_INPUT_TOUCH`，默认跟随 `ENABLE_MOD_DISPLAY_SDL2`，无 SDL 链接依赖），维护多指 `touch_id`/`finger_id`、归一化坐标与压力。
- **Live2D 与 UI 解耦**：
  - `mod_live2d` 硬依赖 `display_host`，无自有主线程 tick，只注册渲染层与输入回调；非无头模式若缺 GLES 能力则拒绝加载。缺失 Cubism 5 SDK 或模型文件时明确上报 `cubism_sdk_unavailable` / `model_file_missing` / `headless_test` / `model_load_failed` 并降级为显式 Stub 着色器（运行期渲染失败上报 `cubism_render_failed`）。**Stub 诊断不代表真机模型渲染成功**。
  - `mod_ui_shell` 直接挂载于 `render_overlay`，不再依赖 `mod_live2d`；`mod_debug_panel`（`builtin.kernel_mgr`）独立于 `mod_ui_shell`，无 SDL/ImGui/GL 链接依赖，默认锁定，可单独卸载或热重载。
- **设备健康监控**：
  - `mod_device_health` 采样 `/proc` 与 `/sys` 的 RAM/swap、CPU 差分、磁盘、温度、在线网卡、ALSA 卡数、IIO 环境光与电源状态；`poll_interval_ms=0` 仅执行启动采样。
  - 预算键 `min_free_ram_mib`、`min_free_disk_mib`、`max_temp_c` 超限时置位 `budget_exceeded` 并发布事件；首采 CPU 为 `-1`，缺失传感器返回明确哨兵而非伪造正常值。**预算仅作告警，不构成 cgroup/RSS 硬限制**。

---

## 4. 构建矩阵、依赖门禁与 FHS 安装布局

### 预设矩阵（[CMakePresets.json](../CMakePresets.json)）

- **6 个本地开发/形态预设**（均默认 `AGENTLUO_BUILD_TESTS=ON`）：
  `tspi3m-dev`、`tspi3m-release`、`tspi3m-voice`、`voice-headless`、`headless-speaker`、`minimal-pcm-speaker`。
- **18 个发行版预设**（均默认 `AGENTLUO_BUILD_TESTS=OFF`，配置期校验目标处理器架构）：

| 发行版 | x86_64（headless / audio / desktop） | ARM64（headless / audio / desktop） |
| --- | --- | --- |
| Debian 12 | `debian-x86_64-{headless,audio,desktop}` | `debian-arm64-{headless,audio,desktop}` |
| Ubuntu 22.04/24.04 | `ubuntu-x86_64-{headless,audio,desktop}` | `ubuntu-arm64-{headless,audio,desktop}` |
| Arch / ALARM | `arch-x86_64-{headless,audio,desktop}` | `arch-arm64-{headless,audio,desktop}` |

> ARM64 `*-arm64-desktop` 使用 `tspi3m-release.json`，要求目标架构的 SDL2/EGL/GLES；需强制校验 Cubism SDK 时传入 `-DAGENTLUO_REQUIRE_CUBISM=ON`。

### 依赖门禁（[CMakeLists.txt](../CMakeLists.txt)）

- **基础工具**：CMake ≥ 3.21（已在 Arch Linux WSL CMake 4.5.1 下通过全矩阵验证，父 CMake 局部为 IXWebSocket 设置最低策略 `3.5`）、C++20 编译器、Threads。
- **按需探测**：
  - `nlohmann_json` ≥ 3.10（非 `AGENTLUO_KERNEL_ONLY` 时启用）；
  - `OpenSSL` ≥ 3.0 仅在启用需要 TLS/加密的模块（`auth`、`sync_*`、`chat_ws`、`call`）时探测；
  - `libcurl` ≥ 7.81 按网络模块探测（已兼容 Ubuntu 22.04）；
  - `SQLite3`、`ALSA` 按对应模块探测；
  - `FFmpeg` 5.1+（`avcodec >= 59`、`avformat >= 59`、`avutil >= 57`、`swresample >= 4` 及 `swr_alloc_set_opts2` / `AVChannelLayout` 符号探测）仅在 `ENABLE_MOD_CODEC_FFMPEG=ON` 时探测（Ubuntu 22.04 启用 codec 需额外提供 FFmpeg 5.1+）；
  - `SDL2` ≥ 2.0.20 + `EGL`/`GLESv2` 仅在启用显示/UI/Live2D 时探测；`libpng` 与 Cubism Core 按需加载。
- **Profile 配置改写**：CMake configure 阶段将 `config/` 复制到构建目录并改写副本（`headless-speaker.json` 按 `ENABLE_MOD_CODEC_FFMPEG` 改写；各 profile 副本在 `ENABLE_MOD_DEBUG_PANEL=OFF` 或 `ENABLE_MOD_INPUT_TOUCH=OFF` 时自动关闭对应项）。安装阶段使用构建目录副本。

### FHS 安装布局与 ELF 闭包规则

- 可执行文件：`${bindir}/agentluo-cpp`；内核库：`${libdir}/agentluo/libagentluo_kernel.so`；模块：`${libdir}/agentluo/modules/libmod_*.so`；Profiles 与主题/布局：`${datadir}/agentluo/`。
- Relocatable RPATH：宿主包含 `$ORIGIN/../${libdir}/agentluo`、`$ORIGIN/../lib/agentluo` 与 `$ORIGIN`；内核为 `$ORIGIN`；模块为 `$ORIGIN/..;$ORIGIN`。
- **ELF 闭包门禁（[verify_elf_closure.py](../packaging/ci/verify_elf_closure.py)）**：
  - 宿主 `agentluo-cpp` 的 `DT_NEEDED` 禁止直接链接任何 `libmod_*.so` 或共享 `ixwebsocket`；
  - `minimal-pcm` 层禁止直接或间接依赖 SQLite、FFmpeg、SDL2、EGL、GLES、Cubism；
  - `headless` 层禁止直接或间接依赖 ALSA、FFmpeg、SDL2、EGL、GLES、Cubism；
  - `voice-headless` 归属 `audio` 层，禁止图形栈；
  - 分包构建（Debian/Ubuntu 与 Arch）采用一次完整动态构建后按 `core` / `audio` / `live2d` 三个 CMake `COMPONENT` 拆包，同版本严格绑定，详细步骤见 [packaging/debian/README.md](../packaging/debian/README.md)。

---

## 5. 当前已完成的 WSL 验证记录

以下均在 **Arch Linux WSL x86_64**（GCC 16.2.1、CMake 4.5.1、Cubism x86_64 SDK 存在）实测通过：

| 验收项 | 结果 | 关键指标 |
| --- | --- | --- |
| `AGENTLUO_KERNEL_ONLY=ON` | ✅ 通过 | `libagentluo_kernel.so` 的 `DT_NEEDED` 仅含 `libstdc++`/`libm`/`libgcc_s`/`libc`/`ld-linux` |
| `tspi3m-dev`（动态 + `AGENTLUO_BUILD_TOOLS=ON`） | ✅ 通过 | **53/53 CTest** 100% 通过；`ui_render_shots` 生成 10 张截图，ZXing 成功解码 3 张配对二维码 |
| `tspi3m-dev`（静态 `AGENTLUO_DYNAMIC_MODULES=OFF`） | ✅ 通过 | 单文件 `agentluo-cpp`，`static_profile_smoke` 1/1、静态 CTest **39/39** 通过 |
| `tspi3m-voice` 与 `tspi3m-release` | ✅ 通过 | Release 构建含 `libmod_ui_shell.so`；`tspi3m-voice` **53/53 CTest** 通过 |
| `minimal-pcm-speaker`（动态 + 静态） | ✅ 通过 | 动态 **30/30**、静态 **26/26 CTest**；ELF 闭包零 SQLite/FFmpeg/图形依赖 |
| `headless-speaker` / `arch-x86_64-headless` / `voice-headless` | ✅ 通过 | 3 形态 Release 构建与 ELF 闭包零图形依赖均通过 |
| `ENABLE_MOD_INPUT_TOUCH=ON/OFF` | ✅ 通过 | `ON` 时 `libmod_input_touch.so` 零 SDL 依赖，`display_input` 双向均通过 |
| Python 套件（`packaging/ci` + `mock_server`） | ✅ 通过 | `packaging/ci` **42/42** + `mock_server` **7/7** 全通过 |

> **已知轻度并发波动备注**：在 Release `-O3` 下运行 `voice-headless` 全量 CTest 时，`tests/unit/test_owner_dispatcher.cpp` 曾出现 1 次生产者快速填满队列返回 `Full` 的竞态波动（单独复跑 3/3 全通过）。

---

## 6. 发行版与目标板端验收步骤

以下命令在目标环境仓库根目录执行（原生 ARM64 chroot 须确保运行 ARM64 用户空间）：

```bash
# 1. 发行版原生构建与测试（示例：Debian 12 ARM64；WSL 原生可换 arch-x86_64-audio）
preset=debian-arm64-audio
cmake --preset "$preset" -DAGENTLUO_BUILD_TESTS=ON
cmake --build --preset "$preset" --parallel 4
ctest --test-dir "build/$preset" -N
ctest --test-dir "build/$preset" --output-on-failure --no-tests=error

# 2. 原生 CI 矩阵校验（含临时安装、ELF 闭包、清环境 ldd 与 --diagnose）
bash packaging/ci/verify_matrix.sh arch-x86_64-headless -DAGENTLUO_BUILD_TESTS=ON

# 3. 交叉编译（WSL x86_64 -> ARM64 Linux；仅构建，不执行目标 ELF）
: "${AGENTLUO_SYSROOT:?请设置完整的 ARM64 目标 rootfs 目录}"
cmake --preset debian-arm64-audio -B build/debian-arm64-audio-cross \
  -DCMAKE_TOOLCHAIN_FILE=cmake/toolchains/aarch64-linux.cmake \
  -DAGENTLUO_SYSROOT="$AGENTLUO_SYSROOT"
cmake --build build/debian-arm64-audio-cross --parallel 4
```

**交叉工具链说明**：[cmake/toolchains/aarch64-linux.cmake](../cmake/toolchains/aarch64-linux.cmake) 使用 `aarch64-linux-gnu-gcc/g++`，**仅接受完整目标 rootfs**，会显式拒绝 GCC 支持前缀目录，同时隔离目标 `include`/`lib`/`pkg-config` 并清空宿主 `PKG_CONFIG_PATH`。切勿复用原生 `CMakeCache.txt` 或在 x86_64 宿主上直接执行 ARM64 产物。

```bash
# 4. 泰山派 3M 目标板端全量验收（不可用裁剪 preset 替代）
cmake --preset tspi3m-dev -DAGENTLUO_BUILD_TESTS=ON
cmake --build --preset tspi3m-dev --parallel 2
ctest --test-dir build/tspi3m-dev -N
ctest --test-dir build/tspi3m-dev \
  -R '^(kernel_modules|storage_audio|display_device_health)$' \
  --output-on-failure --no-tests=error
bash tools/run_device_verification.sh tspi3m-dev device-verification.log
```

### 尚待目标环境实测的验收清单

WSL 无头与 CPU 离屏验证**不能**替代以下真机与多发行版实测：
1. **多发行版原生构包与安装**：Debian 12、Ubuntu 22.04/24.04（`amd64`/`arm64`）与 Arch/ALARM 实机构包、升级与 `systemd` 启停（见 [voice-deployment.md](../packaging/systemd/voice-deployment.md)）。
2. **真实图形与触控硬件**：RK3576 / Mali-G52 上的透明窗口与 EGL/GLES 3.2 渲染、真实 Cubism 5 模型加载与帧率、实体多指触控、息屏降频与 sysfs 背光唤醒。
3. **无 Cubism SDK 独立构建**：在不含 `third_party/CubismSdkForNative` 的干净环境中验证默认 Stub 降级与 `-DAGENTLUO_REQUIRE_CUBISM=ON` 显式报错。
4. **真实音频与系统稳定性**：目标声卡 ALSA 采集/播放时延、全双工打断、历史回放抢占、ARM64 动态模块热卸载，以及长时运行下的 RSS、温度与磁盘预算告警。
5. **生产服务端端到端联调**：真实 HTTPS 证书、协议条款门控、扫码配网与多端消息同步对账。
