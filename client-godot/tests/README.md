# Godot 测试入口

测试基于锁定的 Godot 4.7.1 与本地 Python 环境，所有默认回归均在本地回环地址与隔离临时目录运行，不连接公共服务器，也不读取本机真实账号或数据。

## 准备与隔离机制

1. 安装 Godot 4.7.1 standard。脚本会校验 `--version` 输出与可执行文件 SHA-256，不匹配会直接退出。
2. 准备 Python 3.11+，按需安装对应依赖：
   - `tests/requirements-auth.txt`（账号与原生加密互操作）
   - `tests/requirements-websocket.txt`（网络组）
   - `tests/requirements-features.txt`（功能组）
   - `tests/requirements-visual.txt`（GPU 截图）
   - `tests/requirements-complexity.txt`（圈复杂度检查）
3. 首次检出或修改资源后，先执行一次资源导入再跑行为测试。

Python 测试运行器会为 Godot 子进程创建一次性 `APPDATA` 与 `LOCALAPPDATA`（结束后清理），`run_security_interop.py` 使用独立临时目录。判定测试通过必须同时满足：退出码为 0、输出包含 `: PASS`、且不含 `FAIL:`、`SCRIPT ERROR:` 或 `Parse Error:`。

## 四组默认回归

在 `client-godot` 目录执行：

```powershell
$engine = '<Godot 4.7.1 可执行文件>'
$python = '<已安装测试依赖的 python.exe>'

.\scripts\check.ps1 -Godot $engine -Python $python
.\scripts\check_accounts.ps1 -Godot $engine -Python $python
.\scripts\check_network.ps1 -Godot $engine -Python $python
.\scripts\check_features.ps1 -Godot $engine -Python $python
```

| 分组 | 覆盖范围 |
| --- | --- |
| `check` | 冷启动资源导入、圈复杂度门禁、场景与主题、角色、离线预览、TLS、音频、日志、历史、存储和设置等单元测试 |
| `accounts` | 原生加密互操作、账号协议、登录状态、账户页、窗口切换、登录界面与依赖边界 |
| `network` | WebSocket 传输、`chat.ready`、TLS/WSS 诊断、发送回执、实时聊天、语音聊天与角色触摸上报 |
| `features` | 历史同步与图片、设置、模型流式委托、用户语音、头像同步、缓存策略、旧端媒体导入、动态与扩展接口 |

常用脚本参数：

- `check.ps1`：支持 `-ImportOnly`（仅导入）、`-SkipImport`（跳过导入直奔检查）、`-Python <python.exe>`。
- `check_features.ps1`：支持 `-TimeoutSeconds <秒>` 覆盖 `run_feature_tests.py` 的单用例超时（普通 60s、整应用慢用例 180s、GPU 模式至少 180s）。

## 单独运行

各 Python runner 支持通过 `--script` 运行单个脚本，加 `--gpu` 可在真实窗口下执行布局或截图验收：

```powershell
python .\tests\run_feature_tests.py --godot $engine --script res://tests/test_preferences.gd
python .\tests\run_account_tests.py --godot $engine --script res://tests/test_account_api.gd
python .\tests\run_websocket_tests.py --godot $engine --script res://tests/test_websocket_transport.gd
python .\tests\run_history_tests.py --godot $engine --script res://tests/test_history_sync.gd
python .\tests\run_dynamics_tests.py --godot $engine --script res://tests/test_dynamics.gd
```

| runner | 默认超时 | 备注 |
| --- | --- | --- |
| `run_account_tests.py` | 40 秒 | 无额外开关 |
| `run_websocket_tests.py` | 45 秒 | 支持 `--gpu` |
| `run_history_tests.py` | 40 秒 | 无额外开关 |
| `run_dynamics_tests.py` | 60 秒 | 支持 `--gpu` |
| `run_feature_tests.py` | 60 秒（慢用例 180 秒） | 支持 `--gpu` 与 `--timeout <秒>` |
| `run_security_interop.py` | 固定流程 | 只接受 `--godot` |

不依赖本地模拟服务的单元测试可直接由 Godot headless 启动：

```powershell
& $engine --headless --path . --script res://tests/test_ui_scenes.gd
```

主要独立测试入口速览：

| 类别 | 脚本示例（相对 `tests/`） | 说明 |
| --- | --- | --- |
| 流式与传输 | `feature/test_model_stream.gd`、`feature/test_data_transfer_api.gd`、`feature/test_data_transfer_controller.gd` | 需 `run_feature_tests.py`；覆盖 SSE 分片、断点取消与导入导出控制器 |
| 媒体与迁移 | `feature/test_user_audio.gd`、`feature/test_avatar_sync.gd`、`feature/test_data_import.gd`、`ui/test_data_export.gd` | 直接 Godot 运行；覆盖用户语音解码、头像 ETag/304 与导入导出界面 |
| 存储与缓存 | `storage/test_cache_policy.gd`、`storage/test_python_media_migration.gd` | 直接 Godot 运行；覆盖缓存清理与旧 Python 客户端媒体迁移 |
| TLS 诊断 | `websocket/test_tls_diagnostics.gd` | 需 `run_websocket_tests.py`；覆盖 HTTP/WSS、证书字段与退出码 |

## GPU、原生窗口与音频验收

涉及截图、真实窗口行为和布局像素的用例必须在真实图形会话中运行（加 `--gpu` 或直接去掉 `--headless`），不能用 headless 结果代替。调用 Python 原生驱动（如 `ui/test_native_window_controls.gd`）前需先设置 `$env:GODOT_TEST_PYTHON = $python`。

| 验收领域 | 代表脚本（相对 `tests/`） | 启动要求 |
| --- | --- | --- |
| 设置、缓存与主题 | `ui/test_settings_control_states.gd`、`ui/test_settings_export_layout.gd`、`ui/test_cache_usage_ring.gd`、`ui/test_audio_settings.gd`、`ui/test_ui_style_application.gd` | `--gpu` 或直接 Godot（部分支持 headless） |
| 弹窗、控件与登录 | `ui/test_modal_visual_contract.gd`、`ui/test_action_and_icon_styles.gd`、`ui/test_login_presentation.gd`、`ui/test_login_style.gd`、`ui/test_logout_confirmation.gd` | GPU 或非 headless 窗口 |
| 聊天、气泡与动态 | `ui/test_bubble_sizing.gd`、`ui/test_image_bubble_sizing.gd`、`ui/test_chat_reading_buttons.gd`、`ui/test_chat_timestamps.gd`、`ui/test_chat_review_layout.gd`、`ui/test_dynamics_review_actions.gd`、`ui/test_dynamics_reading_position.gd` | `--gpu`（气泡与阅读按钮支持 headless） |
| 角色、原生窗口与截图 | `avatar/test_avatar_interaction.gd`、`avatar/test_avatar_render.gd`、`ui/test_native_window_controls.gd`、`capture_release_ui.gd`、`capture_dynamics_ui.gd`、`capture_voice_ui.gd`、`capture_dropdown_ui.gd` | 必须真实图形会话（非 headless / `--gpu`） |

Windows 音频输出冒烟测试（向默认播放设备输出短合成音并校验混音非零，不代表人工听感）：

```powershell
& $engine --headless --audio-driver WASAPI --path . --script res://tests/media/test_reply_audio.gd
```

## Python 静态自检与圈复杂度门禁

```powershell
python .\tests\test_dependency_boundaries.py
python .\tests\test_review_documentation.py
python .\tests\test_check_gate.py
python .\tests\test_build_prompt.py
python .\tests\test_complexity_check.py
python .\scripts\check_complexity.py
```

- `check_complexity.py`（支持 `--format json`）对 `src/`、`tests/`、`scripts/`、自有 `native/` 源码、`SConstruct` 与 `assets/` shader 执行圈复杂度检查，固定阈值为 `10`（`<= 10` 合法）。历史存量登记在 `scripts/complexity_baseline.json` 中并执行棘轮策略（只降不升），新增或修改函数必须 `<= 10`。解析失败或缺失检查依赖直接失败，不跳过。
- CI 的 `godot-static` 作业只运行上述静态自检，不启动 Godot 也不跑 GPU/导出测试。

## TLS 测试夹具

`tests/fixtures/tls/` 中的证书与私钥仅用于 `tests/websocket/test_tls_diagnostics.gd` 与 `tests/test_tls_trust.gd` 的本地回环测试，不对应任何真实服务：

- `ca.pem` / `ca.key`：测试根 CA，有效期至 2036-11-28。
- `trusted_server.*`：由测试 CA 签发，SAN 包含 `DNS:t20.local,IP:127.0.0.1`。
- `untrusted_server.*`：自签证书，用于验证不可信证书拦截。

上述私钥为公开测试材料，严禁用于生产环境。重新生成命令见 `tests/websocket/test_tls_diagnostics.gd` 顶部注释。

## 编写约定与已知边界

- 测试入口之间禁止互相导入，共享辅助放入 `tests/support/`；移动或删除 `.gd` 测试时须同步处理 `.uid` 与调用入口。
- 失败、取消、账号隔离与资源释放用例须自建隔离状态与临时目录，截图与日志统一输出到 `artifacts/`（不提交 Git）。
- `tests/fixtures/chat/reply_events.json` 由 `run_websocket_tests.py` 先经旧 Python 协议解析器校验再回放给 Godot，确保跨端消息契约一致。
- GPU 界面缩放截图不能替代系统 DPI 切换、多显示器、Windows 10、集成显卡、真实语音/模型供应商及公网服务端验收。

## 相关文档

- [客户端说明](../README.md)
- [使用说明](../PREVIEW.md)
