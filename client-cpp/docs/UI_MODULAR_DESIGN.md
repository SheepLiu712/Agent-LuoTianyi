# AgentLuo 模块化 UI 微内核与带屏交互规格

本文统一描述 `client-cpp` 的模块化 UI 架构、公共契约、带屏语音伴侣/桌面双形态交互规格、零硬编码布局与主题、插件扩展机制及自动化验证边界。

UI 基于 Dear ImGui 实现，运行于 SDL2/EGL/GLES 3.2 显示宿主之上；语音优先布局、真实 29×29 配对二维码、日夜双主题、内置插件、声明式 JSON 插件与独立维护面板均已落地。

---

## 1. 模块边界与显隐解耦

| 模块 | 职责 |
|---|---|
| `mod_display_sdl2` | 创建 SDL2/EGL/GLES 3.2 窗口，拥有显示上下文、图层宿主与输入路由服务；支持无窗口测试配置、空闲降频与 sysfs 背光控制。 |
| `mod_input_touch` | 独立可选触控模块（零 SDL 链接依赖），消费 `TouchContactEvent`，按 `touch_id` 与 `finger_id` 维护多点接触并转发归一化坐标、压力与取消事件。 |
| `mod_live2d` | 注册 Live2D 渲染层与输入回调，消费 `StageBoundsEvent` 与背景层共用舞台边界；缺少 Cubism 5 SDK 时使用显式 Stub 实现。 |
| `mod_ui_shell` | 注册 `IUiShellService` 与 `IUiActionService`，管理布局引擎、插件注册表、主题、Chrome/Surface 渲染、状态存储、动作路由、14 个内置插件与 JSON Schema 渲染器。 |
| `mod_debug_panel` | 独立注册 `builtin.kernel_mgr` 维护插件（零 SDL/ImGui/GL 链接依赖），硬依赖 `ui_shell`，默认锁定，可单独热插拔。 |
| `mod_pairing` | 提供局域网配网服务、6 位轮换码与 29×29 内存二维码点阵，认证插件直接消费点阵绘制可扫描二维码。 |

**UI 显隐与后端生命周期解耦**：
- 隐藏任意插件的 UI 偏好（`ui_visible = false`）**不会**停止其对应的后端 `.so` 模块。
- 卸载后端模块时，依赖该模块的插件自动隐藏；语音模式（`layout_mode == "voice"` 且 `navigation == "none"`）下屏蔽桌面登录弹窗，并在绘制层、插件列表与动作路由中统一使 `builtin.auth` 的 `effectively_visible` 为 `false`。

---

## 2. 双形态交互规格

- **带屏语音伴侣（`tspi3m-voice` / `voice` 预设）**：
  - 舞台优先：横竖屏复用同一布局模型，按宽高比自适应停靠并保留 ≥ 55% 舞台空间，隐藏导航 Dock（零按钮导航）。
  - 未登录状态：语音 HUD 展示琥珀色状态点与「未登录」（禁用点击弹窗），主舞台认证卡片直接绘制 `mod_pairing` 生成的 29×29 可扫描二维码（四模块白色静区）、局域网短地址与 6 位轮换配对码。
  - 已登录状态：语音 HUD 切换为绿色状态点与当前用户名，支持字幕、待机轮播与语音状态波形反馈。
- **Linux 桌面与开发形态（`tspi3m-dev` / `tspi3m-release` / `rail` 预设）**：
  - 保留可自定义的侧边/顶底 Dock 导航与滑出抽屉（`rail_left`、`bottom_dock`、`zen` 预设）。
  - 桌面登录弹窗采用上方独立标签、下方满宽输入与自适应横排操作按钮，避免窄窗口裁切与多余滚动条。
- **无屏语音与交互边界**：
  - 无屏系统级语音请使用 `voice-headless` 预设（启用 17 个非图形语音模块，关闭 `display_sdl2`、`input_touch`、`live2d`、`ui_shell` 与 `debug_panel`）。
  - 触控层保留多指 `touch_id`/`finger_id`/压力，但通用滑动、双指缩放与长按手势识别尚未实现。
  - `mod_debug_panel`（`builtin.kernel_mgr`）每次加载后均默认锁定，可独立停用而不影响主界面。

---

## 3. 公共契约

UI 契约位于 `src/contracts/include/agentluo/contracts/`（遵循模块 ABI **v5** 与公共契约 **5.0**）：

- **`IUiShellService`**（`ui_shell.hpp`）：定义插件注册/注销、JSON 插件装载、显隐与排序、槽位、布局预设、主题切换、抽屉控制与插件枚举。
- **`IUiActionService`**（`ui_action.hpp`）：提供异步 `submit(action, args)` 与同步 `snapshot()`；UI 控件、本地 `local_ipc` 与集成测试共用同一动作路由。
- **槽位与布局**（`ui_layout.hpp`）：`UiSlot` 取值为 `HudLeft`、`HudRight`、`DockDrawer`、`DockOverlay`、`Overlay`、`Modal`、`StageWidget`；布局引擎计算舞台边界并通过 `StageBoundsEvent` 广播。

公共契约不兼容变更受 ABI v5 指纹门禁校验，部署须整套重编（见 [ABI-COMPATIBILITY.md](ABI-COMPATIBILITY.md)）。

---

## 4. 零硬编码布局与日夜双主题

- **`config/ui_layout.json`**：外置默认布局几何参数、停靠边、抽屉比例、舞台避让与 4 套预设（`voice`、`rail_left`、`bottom_dock`、`zen`）。`tspi3m-voice.json` 默认激活 `voice` 预设，用户保存的布局覆盖优先。
- **`config/ui_themes.json`**：外置 **天依蓝（`light_tianyi`，日间底色 `#f1f8fc`）** 与 **月光紫（`dark_moonlight`）** 配色、舞台渐变/星点令牌、间距、字号、触控尺寸与中文字体候选列表；内置回退默认值位于 `modules/mod_ui_shell/src/theme_defaults.inc`。支持光感阈值自动切换日夜主题（默认 `80 lux`）。

---

## 5. 插件与扩展机制

- **内置插件**：位于 `modules/mod_ui_shell/builtin_plugins/`；微内核实现拆分至 `modules/mod_ui_shell/src/`（布局引擎、插件注册表、Chrome/Surface 渲染器、状态存储、动作路由、异步桥接、SDL/ImGui 宿主与 Schema 子模块）。
- **原生 `.so` 插件**：通过 `UiPluginDescriptor` 向 `IUiShellService` 注册，模块停止时自动注销以保证回调与 DSO 生命周期一致；第三方原生插件须使用匹配的 ABI v5 与公共契约 5.0 构建。
- **零编译声明式 JSON 插件**：运行时自动扫描 `config_dir/ui_plugins/`（含 `profiles/` 父目录的 `ui_plugins/`）与 `data_dir/ui_plugins/`，通过 `UiPluginActionEvent` / `ui.plugin_action` 与快照交互。
  - 样例位于 [examples/ui_plugins/example_pomodoro.json](../examples/ui_plugins/example_pomodoro.json)（默认不复制、不安装）；
  - 运维部署目录为 `config/ui_plugins/`（随 `live2d` 组件安装到 `<prefix>/share/agentluo/ui_plugins/`）。

---

## 6. 自动化验证与真机边界

UI 测试覆盖 `tests/integration/test_ui_shell.cpp`、`tests/integration/test_ui_builtin_plugins.cpp`、`tests/integration/test_ui_shell_integration.cpp`、`tests/integration/test_display_input.cpp` 与 `tests/unit/test_debug_panel.cpp`（基于共享核心 `ui_shell_cpu` 在无窗口纯 CPU 模式下运行）：

```bash
# 按标签运行全部 UI 与显示测试
ctest --test-dir build/tspi3m-dev -L 'ui|display' --output-on-failure

# 构建并运行 CPU 离屏截图工具（输出 10 组横/竖屏、日/夜主题、配对二维码与桌面面板 PPM）
cmake --preset tspi3m-dev -DAGENTLUO_BUILD_TOOLS=ON
cmake --build --preset tspi3m-dev --target ui_render_shots
./build/tspi3m-dev/ui_render_shots build/tspi3m-dev/shots
```

WSL 下已完成 `tspi3m-dev`（53/53 CTest）、`tspi3m-voice`（53/53 CTest）与横屏/竖屏/桌面三张配对二维码的 ZXing 实测解码校验。真实 GLES/GPU 合成（含透明窗口背景）、实体多指触摸屏、sysfs 背光、RK3576 帧率与整机功耗仍须在目标硬件上实机验收。
