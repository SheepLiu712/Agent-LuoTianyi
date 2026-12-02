# AgentLuo Godot Windows 客户端

AgentLuo 的独立 Windows x64 桌面客户端，使用 Godot 4.7.1 构建。当前源码版本为 `0.2.0.12`，版本号以 `release.json` 为准。

客户端提供 Live2D 角色、WebSocket 文字聊天、流式语音播放、本地聊天历史、私人动态、设置与诊断日志。本客户端与旧 Python 客户端相互独立，不自动导入其凭据或聊天记录（可在“缓存与导入”页按需只读导入语音和图片缓存）。

## 环境要求

| 用途 | 要求 |
| --- | --- |
| 运行 | Windows x64 |
| 打开工程 | Godot 4.7.1 standard，版本输出必须为 `4.7.1.stable.official.a13da4feb` |
| 导出发布包 | Godot 4.7.1 导出模板 |
| 构建与测试脚本 | PowerShell 5.1+ |
| 重建 Live2D 插件或原生扩展 | Visual Studio 2022 C++ Build Tools、Python 3.11.9、SCons 4.7.0 |
| 运行测试与静态检查 | Python 3.11+，按 `tests/requirements-*.txt` 安装依赖 |
| 生成单文件 EXE | .NET Framework 4.x 的 `csc.exe` |

`dependencies.lock.json` 锁定了 Godot 引擎、导出模板、CA 证书包、`gd_cubism`、原生扩展和 `godot-sqlite` 的版本与 SHA-256。`scripts/common.ps1` 会在各 PowerShell 入口执行前校验 Godot 版本输出与可执行文件 SHA-256。

## 打开工程

1. 安装 Godot 4.7.1 standard。
2. 在 Godot 项目管理器中导入 `client-godot/project.godot`。
3. 首次打开等待资源导入完成后，再运行主场景。

客户端运行数据默认写入 `%APPDATA%\AgentLuo-Godot`，不写入安装或工程目录。

## 构建与单文件打包

### 构建 Windows 发布包

在 `client-godot` 目录运行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\build.ps1
```

常用参数：

| 参数 | 说明 |
| --- | --- |
| `-Version <版本>` | 指定版本号；不传时交互输入，直接回车沿用 `release.json` |
| `-Godot <exe>` | 指定 Godot 可执行文件；不传时读取 `GODOT_BIN`，仍为空则交互输入 |
| `-OutputDirectory <目录>` | 发布目录的父目录，默认 `dist` |
| `-Package:$false` | 只导出目录，不生成 ZIP |

版本号必须为三段或四段数字（每段 `0..65535`，无前导零），脚本会同步写入 `release.json`、`project.godot`（`config/version`）和 `export_presets.cfg`（`application/file_version` 与 `application/product_version`，三段版本自动补 `.0`）。

默认输出到 `dist/agentluo-<版本>/` 与 `artifacts/agentluo-<版本>.zip`。版本以 `release.json` 为准，发布前需重新运行 `scripts/build.ps1` 导出。同版本已存在时会自动追加时间戳与随机后缀保留旧产物；导出过程先写入临时目录，全部检查通过后再原子移动。

完整发布目录必须包含 `agentluo.exe`、`agentluo.pck`、`release.json`、`PREVIEW.md`、`licenses/`、`windows_security.dll`、`libgd_cubism.windows.release.x86_64.dll` 和 `libgdsqlite.windows.template_release.x86_64.dll`。导出后可单独校验：

```powershell
python .\tests\verify_release_archive.py .\artifacts\agentluo-0.2.0.12.zip .\dist\agentluo-0.2.0.12
```

脚本中的 `--headless --quit-after 3` 仅验证程序可启动，不代表界面、GPU 或实机运行正常。

### 生成单文件 EXE

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\build_single.ps1 -Version 0.2.0.12
```

脚本将已有的 `dist/agentluo-<版本>` 打包为自解压 EXE（默认输出到桌面），首次启动时解压到 `%LOCALAPPDATA%\AgentLuo-Single\<启动器版本>` 再启动 `agentluo.exe`，用户数据仍写入 `%APPDATA%\AgentLuo-Godot`。常用参数包括 `-Build`（先调用 `build.ps1`）、`-BuildDirectory <目录>`、`-OutputDirectory <目录>` 和 `-SkipRunCheck`。

## 重建原生组件

仓库已包含锁定版本的 Windows x64 预编译插件与 shader，日常构建无需重编。仅在升级依赖或修改原生源码后按以下流程重建，并同步更新 `dependencies.lock.json`：

### Live2D 插件（gd_cubism）

1. 检出 `dependencies.lock.json` 中 `gd_cubism.commit` 对应的源码，并将 `godot-cpp` 子模块对齐到 `gd_cubism.godot_cpp_commit`。
2. 按 `gd_cubism` 说明将 Cubism SDK 5-r.1 放入其 `thirdparty/` 目录。
3. 使用 Visual Studio 2022 C++ Build Tools、Python 3.11.9 与 SCons 4.7.0 运行：

```powershell
python .\scripts\build_cubism.py --source '<gd_cubism 源码目录>'
```

脚本会检查工作区干净状态、两个 Git 提交号、SCons 版本和产物 SHA-256，并将输出复制到 `addons/gd_cubism/bin/`。常用参数：`--jobs <数量>`（默认 8）、`--console-encoding utf-8|gbk`。

### 原生扩展（native/）

`native/` 下包含四个 C++ 模块，统一编译为 `addons/windows_security/bin/windows_security.dll`：

| 模块 | 职责 |
| --- | --- |
| `WindowsSecurity` | 使用 CNG RSA-OAEP/SHA256 加密密码，使用当前用户 DPAPI 保护本机凭据与密钥 |
| `WindowsInputMethod` | 查询与切换 Windows 输入法状态 |
| `PcmStreamDecoder` | 解码流式 PCM/AAC 音频并提供波形幅度 |
| `StorageVolume` | 查询磁盘容量与可用空间 |

重建命令（要求 `godot-cpp` 提交号匹配锁定版本、工作区干净且 SCons 为 4.7.0）：

```powershell
python .\scripts\build_security.py --godot-cpp '<锁定版本的 godot-cpp 目录>'
```

若 MSVC 无法处理含中文的源码路径，可先建立目录联接（已写入 `.gitignore`，不会进入仓库或发布包）：

```powershell
New-Item -ItemType Junction -Path .\native\godot-cpp -Value '<真实 godot-cpp 目录>'
```

原生加密互操作测试（仅在本机运行，需 `cryptography` 和 `fastapi`）：

```powershell
python .\tests\run_security_interop.py --godot <Godot.exe>
```

## TLS 信任源与 CA 更新

客户端固定使用 `certs/ca-bundle.pem` 作为唯一的 TLS 信任源，不再读取 Windows 当前用户根证书库或引擎内置 CA 包。`project.godot` 中的 `network/tls/certificate_bundle_override` 指向该文件，`export_presets.cfg` 的 `include_filter` 必须保留 `*.pem`。

采用固定 CA 包的原因是 Godot 4 在 Windows 上默认读取当前用户 ROOT 存储；当系统根存储陈旧或缺少服务端依赖的根证书（例如 `Sectigo Public Server Authentication Root R46`）时，登录会在握手阶段报 `-9984 (MBEDTLS_ERR_X509_CERT_VERIFY_FAILED)`。

### 当前快照

- 来源：<https://curl.se/ca/cacert.pem>（Mozilla CA 包）
- 快照日期：2026-11-16
- 证书数量：118
- SHA-256：`427c064216761a1e72a8b30f0d954d08cb6e4435a82091fb865afd20c8497285`
- 锁记录：`dependencies.lock.json` 中的 `ca_bundle`

### 刷新步骤

1. 下载 `https://curl.se/ca/cacert.pem` 覆盖 `certs/ca-bundle.pem`，保持 LF 换行。
2. 确认文件中包含 `Sectigo Public Server Authentication Root R46`，且证书数不少于 100。
3. 更新 `dependencies.lock.json` 中的 `ca_bundle.snapshot_date` 与 `ca_bundle.sha256`。
4. 运行 `godot --headless --path . --script res://tests/test_tls_trust.gd` 验证信任配置与快照。
5. 对目标服务器做一次联网冒烟，确认 `/auth/public_key` 返回 200 且日志无 `TLS handshake error: -9984`。

### 日志判读与安全边界

- 运行日志的 `system_tls_trust` 事件记录 `trust_source`、`bundle_present`、`bundle_loaded`、`bundle_cert_count`、`bundle_has_r46` 与 `bundle_sha256`。当 `trust_source="bundle_override"` 且 `bundle_loaded=true` 但仍出现 `MBEDTLS_ERR_X509_CERT_VERIFY_FAILED` 时，应排查 `ca-bundle.pem` 是否过期、服务端证书链是否完整、主机名或系统时间是否正确。
- 证书校验失败时，界面会提示服务器证书校验失败，引导用户检查系统时间、代理或安全软件，或联系服务器维护者；原始 mbedTLS 错误写入日志供排查。
- 禁止使用 `TLSOptions.client_unsafe()` 绕过校验。
- 正式连接只允许 HTTPS；仅 `localhost`、`127.0.0.0/8` 和 `[::1]` 允许明文 HTTP 用于本地测试，其余明文地址会在发送账号信息前返回 `INSECURE_SERVER`。

## 测试入口

四组默认回归（在 `client-godot` 目录执行）：

```powershell
$engine = '<Godot 4.7.1 可执行文件>'
$python = '<已安装测试依赖的 python.exe>'

.\scripts\check.ps1 -Godot $engine -Python $python
.\scripts\check_accounts.ps1 -Godot $engine -Python $python
.\scripts\check_network.ps1 -Godot $engine -Python $python
.\scripts\check_features.ps1 -Godot $engine -Python $python
```

| 分组 | 覆盖内容 |
| --- | --- |
| `check` | 冷启动资源导入、圈复杂度门禁、场景与主题、角色、离线预览、TLS、音频、日志、历史、存储和设置单元测试 |
| `accounts` | 原生加密互操作、账号协议、登录状态、账户页、窗口切换与依赖边界 |
| `network` | WebSocket 传输、`chat.ready`、TLS/WSS 诊断、消息回执、实时聊天、语音聊天与角色触摸上报 |
| `features` | 历史同步与图片、动态、模型流式委托、用户语音、头像同步、缓存清理与旧客户端媒体导入、扩展接口 |

Python 静态自检（CI 的 `godot-static` 作业只运行以下检查，不启动 Godot）：

```powershell
python .\tests\test_dependency_boundaries.py
python .\tests\test_review_documentation.py
python .\tests\test_check_gate.py
python .\tests\test_build_prompt.py
python .\tests\test_complexity_check.py
python .\scripts\check_complexity.py
```

单脚本入口、超时规则、GPU/原生窗口验收和编写约定见 [tests/README.md](tests/README.md)。

## 目录结构

| 路径 | 职责 |
| --- | --- |
| `src/application.gd` | 应用入口、主页面切换、日志与生命周期协调 |
| `src/application/` | 账号生命周期、窗口协调、界面风格应用 |
| `src/composition/` | 运行期依赖组装与服务工厂 |
| `src/domain/` | 账号作用域、消息 ID、时间、统一结果对象、角色与地址规则 |
| `src/logging/` | 结构化日志、分段轮转与写盘降级、引擎日志接管、增量诊断 |
| `src/network/` | 统一 HTTP 传输、WebSocket、SSE 流式请求、动态 API、TLS 与可靠发送 |
| `src/session/` | 账号、聊天、消息投递、历史、动态、模型、设置与缓存控制器 |
| `src/storage/` | SQLite 历史与动态存储、音频/图片缓存、原子文件写入与凭据存储 |
| `src/media/` | 图片附件处理、语音播放与原生解码器封装 |
| `src/avatar/` | Live2D 角色驱动、构图、表情、口型与触摸反馈 |
| `src/platform/` | Windows 窗口、文件选择、输入法、DPAPI/RSA 与运行时适配 |
| `src/ui/` | 登录页、聊天页、动态窗口、设置页、日志窗口、通用弹窗与控件 |
| `src/preview/` | 离线预览场景与演示数据 |
| `src/extensions/` | 预留的外观、世界和设备扩展接口 |
| `scenes/` | Godot 场景树文件 |
| `tests/` | Godot 测试、Python 测试运行器、夹具与依赖清单 |
| `scripts/` | 构建、单文件打包、测试入口与圈复杂度脚本 |
| `native/` | C++ 原生扩展源码与 `SConstruct` |
| `addons/` | `gd_cubism`、`godot-sqlite` 与 `windows_security` 插件 |
| `assets/` | 图片、Live2D 模型、图标与 shader |
| `theme/` | Godot 主题资源 |
| `certs/` | 固定 TLS CA 证书包 |
| `licenses/` | 第三方许可与素材来源说明 |

## 本地数据与缓存策略

默认数据根目录为 `%APPDATA%\AgentLuo-Godot`：

| 路径 | 内容 |
| --- | --- |
| `accounts/`、`account.cfg` | 本机账号记录与 DPAPI 保护凭据 |
| `history/` | 聊天记录与动态的 SQLite 数据库 |
| `audio/` | 语音缓存 |
| `images/` | 历史图片缓存 |
| `models/` | 模型配置与受保护的 API Key |
| `reading/` | 阅读进度与未读状态 |
| `logs/` | 按启动划分的 JSONL 分段日志与元数据 |
| `window_layout.cfg` | 界面设置与主窗口分隔布局 |
| `window-geometry.cfg`、`dynamics-window.cfg` | 主窗口与动态窗口位置及尺寸 |

聊天历史在本地 SQLite 缓存以支持离线展示与分页，服务端仍是真实数据源。语音和图片缓存按服务器与账号隔离，单账号默认上限 256 MiB、单条上限 16 MiB，超出后按修改时间从旧到新清理；不会按时间自动过期，可在设置“缓存与导入”页按天数手动清理语音缓存。

## 平台边界

- 当前仅完整实现并支持 Windows x64。Android 与 iOS 尚未完成安全、模型、音频、窗口宿主与权限适配，桌面回归不可替代移动端验证。
- `src/extensions/` 中的外观、虚拟世界与设备接口当前均返回 `NOT_IMPLEMENTED`，界面不提供对应入口。
- 公共服务器联调、真实语音与第三方模型供应商、系统 DPI 切换、多显示器、Windows 10、集成显卡及长时间稳定性需要单独实机验收。

## 相关文档

- [使用说明](PREVIEW.md)
- [测试入口](tests/README.md)
- [第三方许可与素材来源](licenses/RESOURCES.md)
