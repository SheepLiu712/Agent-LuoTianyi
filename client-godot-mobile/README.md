# AgentLuo Godot Android 文字聊天 MVP

独立的 Godot 4.7.1 Android 客户端，只实现文字聊天最小闭环：服务器地址 + 已有账号登录、文字消息收发、历史首屏/分页/重连补取。不复用桌面 `client-godot/` 的运行时代码、场景或 addon。

## 范围

- 仅 Android；Godot 4.7.1，主场景 `res://scenes/mobile_root.tscn`。
- 登录使用服务端 `/auth/public_key` 的 RSA 公钥，密码以 RSA-OAEP（MGF1-SHA256）加密后 Base64 传输，与桌面端算法一致。
- WebSocket 是 `chat.v1` 的文字子集：只声明 `negative_ack_v1`，不声明 `chat_playback_v1`，不发送任何音频播放回执。
- 历史按服务端消息 `uuid` 去重，按 `index` 排序；支持首屏、向上分页、重连缺口补取、`message.committed` / `history.changed` 增量；账号、角色或 `history_epoch` 变化时清空时间线。
- 只持久化非敏感的服务器地址（`user://mobile_settings.json`）。会话、登录令牌、消息令牌、密码不落盘，登出后清除客户端内存会话；这不等同于撤销服务端令牌。

## 非目标

iOS / 鸿蒙、注册、协议签署、记住账号、自动登录、离线历史、媒体/Live2D/语音/通话/动态/数据迁移、模型与角色设置，以及任何服务端改动。

## 目录

```
client-godot-mobile/
  project.godot              # 竖屏、GL Compatibility、MobileApp 自动加载
  export_presets.cfg         # 最小 Android 预设（arm64，INTERNET）
  src/
    account/                 # Android 密码加密适配、登录 HTTP、内存会话
    config/                  # 地址校验、仅服务器地址的本地持久化
    history/                 # 历史 HTTP 与时间线合并/去重/隔离
    network/                 # HTTP 单请求生命周期、chat.v1 WS 状态机、默认值
    ui/mobile_app.gd         # 控制器：绑定场景，驱动登录/聊天/历史
  tests/                     # 离线行为测试
  scenes/ theme/             # 触屏登录页、聊天页与主题
```

## 共享契约

共享协议说明和合成夹具位于 [`contracts/chat_v1/`](../contracts/chat_v1/README.md)。移动端测试直接读取夹具，不复制数据。Python 检查只证明夹具自洽性，不能代替客户端实际 HTTP/WebSocket 行为测试或真实服务端验收。

## UI 节点契约

控制器通过节点名绑定以下场景控件：

- `MobileRoot` 下的 `LoginView`、`ChatView`。
- `LoginView`：`ServerField`、`UsernameField`、`PasswordField`、`LoginButton`、`LoginStatusLabel`、`LoginErrorLabel`。
- `ChatView`：`ConnectionStatusLabel`、`ExitButton`、`HistoryBar`、`LoadOlderButton`、`MessageScroll`、`MessageList`、`EmptyState`、`ComposerStatusBar`、`ComposerStatusLabel`、`MessageInput`、`SendButton`。
- 消息气泡实例化 `res://scenes/components/message_bubble.tscn`，并查找 `Bubble`、`LeadSpacer`、`TrailSpacer`、`MessageText`、`MetaLabel`。

场景名或层级变化时先改本文件和 `src/ui/mobile_app.gd` 的绑定，不要在控制器里硬编码路径。

## 验证

从仓库根目录执行；先在独立 Python 环境安装 `client-godot-mobile/requirements-dev.txt`（沿用桌面 gdtoolkit/cryptography，加上契约测试的 pytest）。`--godot` 接受 Godot **编辑器**可执行文件路径。

```text
python client-godot-mobile/scripts/check.py --godot <Godot-4.7.1-可执行文件>
python -m pytest contracts/chat_v1/tests -q
```

`test_password_encryption` 在桌面只验证失败关闭；Android 分支会用契约里的合成公钥实际调用 `JavaClassWrapper` + JCA，检查 RSA-2048 密文长度和 OAEP 随机性。该分支必须在 Android 运行时执行。2026-12-13 已在 x86_64 模拟器上完成设备证据（见「设备验收清单」）：`JavaClassWrapper` 构造改用官方 4.7 的「同名方法」写法（`.X509EncodedKeySpec(...)`、`.call("PSource$PSpecified", ...)`），实测两次密文均为 256 字节、互不相同，且能被服务端以 OAEP(SHA-256/MGF1-SHA-256/空 label) 解密。

根 CI 的 `godot-build` 在桌面检查之后运行本工程的 `scripts/check.py`。离线通过不表示 APK 可安装，也不证明 Android 输入法、密码桥接、后台恢复或 TalkBack 行为。

## Android 构建

### 官方版本基线

以下版本来自 Godot 4.7 Android 导出文档；MVP 只做 `arm64-v8a` 侧载 APK，不以 Google Play 发布为目标。

| 组件 | 版本 |
| --- | --- |
| Godot | 4.7.1 stable，使用同版本导出模板 |
| JDK | OpenJDK 17 |
| Android SDK Platform | 35 |
| Build-Tools | 35.0.1 |
| Platform-Tools | 35+（含 `adb`） |
| NDK | r28b（`28.1.13356709`） |
| CMake | `3.10.2.4988404` |

Gradle build 是 AAB、显式 min/target SDK 控制和 Android 插件的必要路径。当前 preset 明确关闭 Gradle build，使用 Godot 预编译 APK 模板，不编译自定义原生扩展。密码加密通过 Godot 内置 `JavaClassWrapper` 调用 Android JCA，并显式指定 OAEP 与 MGF1 的 SHA-256 参数，不使用不兼容的 `Crypto.encrypt`，也不需要额外插件。预编译模板的实际 SDK 级别以导出的 APK 为准；本次不声称完成 Google Play 或 16 KB page-size 合规验收。

1. 安装 Godot **4.7.1** 和对应版本的导出模板；不要混用其他版本的模板。
2. 按 [Godot 4.7 Android 导出文档](https://docs.godotengine.org/en/4.7/tutorials/export/exporting_for_android.html)准备上表工具。当前侧载 APK 路线至少需要 JDK 17、SDK Platform 35、Build-Tools 35.0.1 与 Platform-Tools；未启用 Gradle build/插件时不会调用 NDK 与 CMake。
3. 在 Godot Editor Settings 的 Android 导出项配置 Java SDK Path 与 Android SDK Path；SDK 根应包含 `platform-tools/adb`。
4. 打开本工程，选择 `Android` preset。当前为 `arm64-v8a` 侧载 APK，启用 INTERNET，不请求麦克风、相机或存储权限；包名 `com.sheepliu712.agentluomobile` 与 Expo 客户端不同。首次导出使用 debug 签名。
5. 创建 `client-godot-mobile/build/` 后，从仓库根目录执行：

```text
godot --headless --editor --path client-godot-mobile --quit
godot --headless --path client-godot-mobile --export-debug Android build/agentluo-mobile.apk
adb install -r client-godot-mobile/build/agentluo-mobile.apk
```

输出路径相对于 Godot 工程目录。导出后用 `aapt2 dump badging`、`apksigner verify` 核对实际包名、SDK、ABI 与签名，不以 preset 字段代替产物检查。APK、模板、签名文件与 `.godot/` 不提交。release 签名应通过本机凭据或 `GODOT_ANDROID_KEYSTORE_RELEASE_*` 环境变量提供，不写入版本控制。

当前没有 AAB/Google Play 上架目标；AAB、Android 插件与自定义 SDK 级别需要另行配置和验证 Gradle build，参见[官方说明](https://docs.godotengine.org/en/4.7/tutorials/export/android_gradle_build.html)。

## 设备验收清单

- 安装、强制结束后冷启动；打开键盘输入中文，确认输入框和发送按钮可用。
- 保存 HTTPS 服务器地址，重启后核对保留；用已有账号登录，错误凭据有明确提示。开发验证使用合成数据，不读取真实聊天或私人正文。
- 发送文字并核对服务端确认、角色回复、失败状态；不发送音频播放回执。
- 浏览旧页、断网后重连补取，确认重复消息只出现一次；登出/重新登录不串账号或历史代际。
- 切到后台再回来、系统返回键、刘海/系统导航栏安全区与 TalkBack 单独验证。

### 2026-12-13 模拟器验收记录

环境：Godot 4.7.1 stable（同版本导出模板）、Android 15（API 35）x86_64 AVD（720×1280、320 dpi）、JDK 17、Build-Tools 35.0.1；APK 以 debug 签名侧载，包名 `com.sheepliu712.agentluomobile`。服务端为仓库内 `client-godot-mobile/scripts/mock_chat_server.py` 合成服务（RSA-2048 私钥只存在于进程内存），通过 `adb reverse tcp:8765 tcp:8765` 回环访问。

| 检查项 | 结果 | 证据 |
| --- | --- | --- |
| 安装与冷启动 | 通过。`adb install -r` 成功；`am start -W` 冷启动 `LaunchState: COLD`、`TotalTime` 1.1–2.5 s | 启动日志、`05-hostgpu-login.png` |
| 服务器地址持久化 | 通过。重启应用后仍显示 `http://127.0.0.1:8765`；用户名/密码未保留 | `13-restart.png` |
| 登录（真实 OAEP） | 通过。`/auth/public_key` 取公钥，`JavaClassWrapper`+JCA 加密密码，进入聊天页并显示「已连接」 | `07-after-login.png` |
| 历史首屏 | 通过。加载服务端 45 条合成历史，按 index 排序显示 | `07-after-login.png` |
| 发送与回显 | 通过。输入文字发送后出现本地消息气泡，mock 记录 `ws_text index=47`，角色回复「合成回复：已收到…」 | `09-sent.png`、`10-reply.png` |
| 输入焦点与文本输入 | 通过。点击输入框获得焦点（光标/边框可见），`adb shell input text` 文本进入 Godot 输入连接 | `15-ime-probe.png` |
| 软键盘弹出与遮挡 | **未验证**。该 AVD 向系统报告 `qwerty` 硬件键盘（即使 `hw.keyboard=no`），LatinIME 未弹出，无法在模拟器上验证软键盘遮挡与中文 IME | `14-ime-open.png` |
| 返回键、后台恢复、安全区、TalkBack | 未验证，需真机或另立工单 | — |

已知显示问题：mock 回复末尾的「」在模拟器上显示为两个缺字方块，判定为系统字体回退对 CJK 标点的覆盖不全；工程尚未内置中文字体，待补充字体资源后复核。

本机注意：模拟器默认的 `-gpu swiftshader_indirect` 只上报 `GL_MAX_FRAGMENT_UNIFORM_VECTORS=261`，Godot 4.7.1 Compatibility 的 Canvas/Scene 着色器链接失败，界面只剩背景色；改用 `-gpu host`（本机 NVIDIA RTX 4060）后渲染正常。该限制属于模拟器软件 GL，未在真机复现。

内存（估算）：聊天页稳定后 `dumpsys meminfo` 的 `TOTAL PSS≈222 MB`（Native Heap≈128 MB，Java Heap≈9.5 MB，Graphics 0）。这是模拟器数值，不代表真机。

**当前状态：** 文字聊天 MVP 在模拟器上完成安装、冷启动、地址持久化、真实 OAEP 登录、历史首屏、文字发送与角色回复冒烟；软键盘、返回键、后台恢复与 TalkBack 未在该环境验证。规格与验收边界见 [SPEC](../docs/开发进程文档/SPEC/godot-android-chat-mvp.md)。
