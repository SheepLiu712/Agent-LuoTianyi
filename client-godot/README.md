# AgentLuo Godot Windows 客户端

AgentLuo 的独立 Windows x64 桌面客户端，基于 Godot 4.7.1 与 GDScript 构建。

客户端提供 Live2D 角色展示、WebSocket 实时文字聊天、按句流式语音播报、本地 SQLite 聊天历史、私人动态、资源驱动主题配色、数据导入导出、客户端委托模型执行与结构化诊断日志。本客户端与旧 Python 客户端完全独立，不自动扫描或导入旧端凭据与聊天记录（仅在设置页显式操作时按需只读导入语音和图片缓存）。

## 环境要求

| 用途 | 要求 |
| --- | --- |
| 运行环境 | Windows x64 |
| 打开工程 | Godot 4.7.1 standard，版本输出必须为 `4.7.1.stable.official.a13da4feb` |
| 导出发布包 | Godot 4.7.1 导出模板 |
| 构建与检查脚本 | PowerShell 5.1+、Python 3.12（运行测试与复杂度门禁，contract 测试需 `cryptography`） |
| 重建 Live2D 插件或原生扩展 | Visual Studio 2022 C++ Build Tools、Python 3.11.9、SCons 4.7.0 |
| 生成单文件 EXE | .NET Framework 4.x 自带的 `csc.exe` |

`dependencies.lock.json` 通过 SHA-256 锁定了 Godot 引擎、导出模板、CA 证书包、`gd_cubism`、Cubism SDK、原生扩展与 `godot-sqlite`。`scripts/common.ps1` 会在各 PowerShell 入口执行前校验 Godot 版本输出与可执行文件 SHA-256。

## 快速开始

1. 安装锁定的 Godot 4.7.1 standard。
2. 在 Godot 项目管理器中导入 `client-godot/project.godot`。
3. 等待首次资源导入完成后运行主场景（`scenes/main.tscn`）。

客户端运行数据默认写入 `%APPDATA%\AgentLuo-Desktop`，不写入安装目录或工程目录。

## 构建与单文件打包

### 构建 Windows 发布包

在 `client-godot` 目录执行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\build.ps1
```

常用参数：

| 参数 | 说明 |
| --- | --- |
| `-Version <版本>` | 指定版本号；不传时交互输入，直接回车沿用 `release.json` |
| `-Godot <exe>` | 指定 Godot 可执行文件；不传时读取 `GODOT_BIN`，仍为空则交互输入 |
| `-OutputDirectory <目录>` | 发布目录和 ZIP 的父目录，默认仓库根目录下的 `dist` |
| `-Package:$false` | 仅导出目录，不生成 ZIP |

版本号必须为三段或四段数字（每段 `0..65535`，无前导零）。脚本会同步更新 `release.json` 与 `export_presets.cfg`（`application/file_version` 与 `application/product_version`，三段版本自动补 `.0`）；若 `project.godot` 含 `config/version` 也会同步更新。

默认发布到仓库根目录下的 `dist/`，与 Android 安装包使用相同的文件名主干。以 0.6.0 为例，在仓库根目录执行 `./desktop.ps1 -Action build -Single -Version 0.6.0`，会生成发布目录 `AgentLuoChat-release-v0.6.0/`、压缩包 `AgentLuoChat-release-v0.6.0.zip` 和单文件版 `AgentLuoChat-release-v0.6.0.exe`。目标版本已存在时会自动追加时间戳与随机后缀保留旧产物；导出先写入临时目录，检查通过后再原子移动。

完整发布目录必须包含：`agentluo.exe`、`agentluo.pck`、`release.json`、`PREVIEW.md`、`licenses/`、`windows_security.dll`、`libgd_cubism.windows.release.x86_64.dll` 与 `libgdsqlite.windows.template_release.x86_64.dll`。构建脚本会核对启动程序、资源包、三个动态链接库、许可证和发布说明。

目录和单文件启动检查使用隔离目录，等待子进程结束，检查退出码、引擎错误和首帧就绪标记。图形渲染与窗口交互需要在桌面环境另行验证。

### 生成单文件 EXE

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\build_single.ps1 -Version <版本>
```

脚本基于 `scripts/single-launcher/Launcher.cs` 将仓库根目录下已有的 `dist/AgentLuoChat-release-v<版本>/` 打包为同名自解压单文件 EXE，默认写入同一层的 `dist/`。指定 `-Build` 时先重新导出，再打包本次导出的目录。`-OutputDirectory` 可指定本次产物的输出位置，复用其他位置的已有目录时用 `-BuildDirectory` 指定输入。
- 首次启动解压至 `%LOCALAPPDATA%\AgentLuo-Single\<版本号-构建时间>` 后拉起 `agentluo.exe`。
- 启动后自动清理未运行的其他版本目录（含未完成解压的残留）；正在运行或被占用的旧目录留待后续启动清理。
- 用户数据始终保存在 `%APPDATA%\AgentLuo-Desktop`，不参与清理。
- 常用参数：`-Build`（先调用 `build.ps1`）、`-BuildDirectory <目录>`、`-OutputDirectory <目录>`、`-SkipRunCheck`。

## 主题配色

设置页提供七套内置配色。[主题接口](src/ui/appearance_theme.gd)提供注册、读取和保存自定义配色的开发接口。客户端启动时读取用户目录中的 custom_palettes.json。设置页尚无自定义配色编辑器。

## 测试与静态门禁

在仓库根目录执行冷导入与全量自动化回归：

```powershell
python -m pip install -r client-godot/requirements-dev.txt
client-godot/scripts/check.ps1 -Godot D:\godot\godot4.7.1\godot.exe -Group all
```

在 `client-godot` 目录单独运行行为测试或复杂度检查：

```powershell
# 行为回归测试（支持 unit / storage / session / contract / scenes / all）
python tests/run_tests.py --godot D:\godot\godot4.7.1\godot.exe --group all

# GDScript 圈复杂度门禁（单函数上限 15）
python -m unittest discover -s tests -p test_gdscript_complexity.py
python scripts/check_gdscript_complexity.py --all
```

- **PR 自动化门禁**：覆盖 L0 静态/冷导入、L1–L5 行为回归（`unit`、`storage`、`session`、`contract`、`scenes` 五组，脚本数量以检查日志为准）、GDScript 圈复杂度检查（≤ 15）与文档离线链接校验。
- **隔离边界**：`contract` 测试仅连接 `127.0.0.1` 本地夹具，每次运行使用独立临时用户数据目录，不访问外网或真实账号。
- 详细分组、单脚本执行、自检必红、JUnit 输出与 L6 手工验收说明见 [自动化测试说明](tests/README.md)。

## 重建原生组件

仓库已包含锁定版本的 Windows x64 预编译插件与 shader，日常开发与构建无需重编。仅在升级依赖或修改原生代码后重建，并同步更新 `dependencies.lock.json`：

### Live2D 插件（`gd_cubism`）

1. 检出 `dependencies.lock.json` 中 `gd_cubism.commit` 对应源码，并将 `godot-cpp` 子模块对齐至 `gd_cubism.godot_cpp_commit`。
2. 按 `gd_cubism` 文档将 Cubism SDK `5-r.1` 放入其 `thirdparty/` 目录。
3. 使用 Visual Studio 2022 C++ Build Tools、Python 3.11.9 与 SCons 4.7.0 运行：

```powershell
python .\scripts\build_cubism.py --source '<gd_cubism 源码目录>'
```

脚本会校验工作区干净状态、提交号、SCons 版本与产物 SHA-256，并复制输出到 `addons/gd_cubism/bin/`。常用参数：`--jobs <数量>`（默认 8）、`--console-encoding utf-8|gbk`。

### 原生扩展（`native/`）

`native/` 下的五个 C++ 模块统一编译为 `addons/windows_security/bin/windows_security.dll`：

| 模块 | 职责 |
| --- | --- |
| `WindowsSecurity` | 使用 CNG RSA-OAEP/SHA256 加密密码，使用当前用户 DPAPI 保护本机凭据与密钥 |
| `WindowsInputMethod` | 查询与切换 Windows 输入法状态 |
| `PcmStreamDecoder` | 增量解析流式 RIFF/WAVE（PCM/float/extensible），计算幅度与波形 |
| `M4aDecoder` | 通过 Windows Media Foundation 解码内存中的 AAC/M4A 语音 |
| `StorageVolume` | 查询磁盘容量与可用空间 |

重建命令（要求 `godot-cpp` 提交号匹配锁定版本、工作区干净且 SCons 为 4.7.0）：

```powershell
python .\scripts\build_security.py --godot-cpp '<锁定版本的 godot-cpp 目录>'
```

若 MSVC 无法处理含中文的源码路径，可创建目录联接（已写入 `.gitignore`）：

```powershell
New-Item -ItemType Junction -Path .\native\godot-cpp -Value '<真实 godot-cpp 目录>'
```

## TLS 信任源与 CA 更新

客户端固定使用 `certs/ca-bundle.pem` 作为唯一 TLS 信任源（通过 `project.godot` 的 `network/tls/certificate_bundle_override` 指定），不再读取 Windows 当前用户根证书库或引擎内置 CA 包；`export_presets.cfg` 的 `include_filter` 必须保留 `*.pem`。该策略可避免 Windows 根存储陈旧或缺少 `Sectigo Public Server Authentication Root R46` 时在握手阶段报 `-9984 (MBEDTLS_ERR_X509_CERT_VERIFY_FAILED)`。

### 当前 CA 快照

- 来源：<https://curl.se/ca/cacert.pem>（Mozilla CA 包）
- 快照日期：2026-11-16
- 证书数量：118
- SHA-256：`427c064216761a1e72a8b30f0d954d08cb6e4435a82091fb865afd20c8497285`
- 锁记录：`dependencies.lock.json` 中的 `ca_bundle`

### 刷新步骤

1. 下载 `https://curl.se/ca/cacert.pem` 覆盖 `certs/ca-bundle.pem`（保持 LF 换行）。
2. 确认包含 `Sectigo Public Server Authentication Root R46` 且证书数不少于 100。
3. 更新 `dependencies.lock.json` 中的 `ca_bundle.snapshot_date` 与 `ca_bundle.sha256`。
4. 对目标服务器执行联网冒烟，确认 `/auth/public_key` 返回 200 且日志无 `TLS handshake error: -9984`。

### 日志判读与安全边界

- 日志事件 `system_tls_trust` 记录 `trust_source`、`bundle_present`、`bundle_loaded`、`bundle_cert_count`、`bundle_has_r46` 与 `bundle_sha256`。
- 禁止使用 `TLSOptions.client_unsafe()` 绕过证书校验。
- 正式连接强制 HTTPS；仅 `localhost`、`127.0.0.0/8` 与 `[::1]` 允许本地明文 HTTP，其余明文地址在发送凭据前返回 `INSECURE_SERVER`。

## 目录结构

客户端不使用 Autoload，启动入口为 `scenes/main.tscn`，由 `src/application/app_shell.gd` 驱动生命周期，经 `src/composition/application_services.gd` 显式装配所有服务。

| 路径 | 职责 |
| --- | --- |
| `src/application/` | 应用入口 `app_shell.gd`、页面切换、窗口协调、主题状态与生命周期 |
| `src/composition/` | 运行期依赖装配根与服务工厂 |
| `src/domain/` | 账号作用域、消息 ID、时间、统一结果、角色与地址规则 |
| `src/logging/` | 四域结构化 JSONL 日志、自动脱敏、轮转保错、引擎日志接管与诊断 |
| `src/network/` | HTTP / WebSocket / SSE 传输、TLS、可靠发件箱与各业务 API |
| `src/session/` | 账号、聊天、历史同步、消息投递、动态、模型执行、迁移与缓存控制器 |
| `src/storage/` | SQLite 历史与动态仓储（结构版本 103）、文件缓存、原子写入与凭据存储 |
| `src/media/` | 图片校验与解码、TTS 与用户语音播放、流式波形与原生解码封装 |
| `src/avatar/` | Live2D 角色驱动、构图、表情、口型与触摸反馈 |
| `src/platform/` | Windows 窗口、文件选择、输入法、DPAPI/RSA 与运行时端口适配 |
| `src/ui/` | 登录页、聊天页、动态页、11 个设置子页、颜色解析与配色注册表、日志窗口、通用弹窗与控件 |
| `src/preview/` | 离线预览场景与演示数据 |
| `src/extensions/` | 预留的外观、世界与设备扩展接口（当前返回 `NOT_IMPLEMENTED`） |
| `scenes/` | 41 个 Godot 场景树文件 |
| `theme/` | 资源驱动主题、7 套内置配色与自定义配色注册表相关资源 |
| `scripts/` | 构建、单文件启动器（`single-launcher/`）、测试入口与复杂度检查脚本 |
| `native/` | C++ 原生扩展源码与 `SConstruct` |
| `addons/` | `gd_cubism`、`godot-sqlite` 与 `windows_security` 插件 |
| `assets/` | 图片、Live2D 模型、昼夜图标与 shader |
| `certs/` | 固定 TLS CA 证书包 |
| `licenses/` | 第三方许可与素材来源说明 |
| `tests/` | 自动化行为回归测试套件与本地夹具 |

## 本地数据与缓存策略

默认数据根目录为 `%APPDATA%\AgentLuo-Desktop`：

| 路径 | 内容 |
| --- | --- |
| `accounts/`、`account.cfg` | 本机账号记录与 DPAPI 保护凭据 |
| `history/` | 聊天记录与动态的 SQLite 数据库（按账号作用域隔离） |
| `audio/` | 语音缓存 |
| `images/` | 历史图片缓存 |
| `models/` | 模型配置与受保护的 API Key |
| `reading/` | 阅读进度与未读状态 |
| `logs/` | 按启动划分的 JSONL 分段日志与元数据 |
| `custom_palettes.json` | 用户自定义主题配色配置（原子写入与容错回退） |
| `window_layout.cfg` | 界面设置与主窗口分隔布局 |
| `window-geometry.cfg`、`dynamics-window.cfg` | 窗口位置及尺寸、动态页分栏比例 |

- **缓存治理**。用户语音和图片按服务器、用户标识和角色隔离，共享默认 512 MiB 的容量上限。超限时优先删除最久未使用的文件。角色合成语音不计入限额，清理时保留角色语音和正在播放的用户语音。 设置页支持按 1、3、6 个自然月或全部范围清理媒体。单独选择“清理全部本地缓存”并确认后，还会清除已确认的本地消息和历史同步范围，保留待发消息、动态和设置。聊天历史从服务端重新同步。
- **迁移临时文件安全**：数据导出下载、目录解包暂存与文件替换备份统一使用 `Crypto` 生成的 32 位随机 hex 同目录临时名称（`<基名>.lty-tmp.<32位hex><后缀>`），分配前检查冲突且绝不删除用户原有的 `.part` / `.bak` / `.part-dir` 同名文件。

## 平台边界

- 当前仅完整实现并支持 **Windows x64**；Android 与 iOS 尚未完成安全、模型、音频、窗口宿主与权限适配。
- `src/extensions/` 中的外观、虚拟世界与设备扩展接口当前均返回 `NOT_IMPLEMENTED`，界面不暴露入口。
- 公共服务器联调、真实语音与第三方模型供应商、系统 DPI 切换、多显示器、Windows 10、集成显卡及长时间稳定性需在 L6 实机验收阶段单独覆盖。

## 相关文档

- [使用说明](PREVIEW.md)
- [自动化测试说明](tests/README.md)
- [第三方许可与素材来源](licenses/RESOURCES.md)
