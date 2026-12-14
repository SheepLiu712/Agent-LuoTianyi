# AgentLuo 语音部署指南

面向嵌入式 Linux 部署维护者。以下命令供在目标 Linux 实机执行，不代表已在目标硬件完成安装或真机验收；示例服务器地址须替换为实际 HTTPS 地址。

## 1. 两种完整 host，必须二选一

| 场景 | 服务与固定 profile | 身份 |
| --- | --- | --- |
| 无屏、系统常驻 | system：`agentluo-voice.service`；`voice-headless.json` | `agentluo`，附加组 `audio` |
| 已有 Wayland / 本地 X11 会话 | user：`agentluo-voice-session.service`；`tspi3m-voice.json` | 实际登录用户 / compositor 用户 |

`voice-headless` 预设启用 17 个非图形业务模块，保留配对、认证、聊天、SQLite、ALSA、通话、编解码、回放、本地 IPC 和诊断。与 `tspi3m-voice` 相比，无屏配置去掉 `display_sdl2`、`input_touch`、`live2d`、`ui_shell`、`debug_panel`。带屏配置默认使用 `voice` 布局，未登录时认证卡片显示配对二维码、地址与配对码。

两者使用同一配对端口 `8721` 和 ALSA `default` 播放/采集设备，有端口冲突与音频争用风险，不提供自动 fallback。跨 system/user manager 不能靠 `Conflicts=` 自动互斥；必须先停另一模式和通用 `agentluo.service`。多个登录用户须逐一停用其 voice user unit。

## 2. 平台、包与路径

| 平台 | 架构名称 | 无屏所需包 | 图形追加包 |
| --- | --- | --- | --- |
| Debian 12 / Ubuntu 24.04 | `amd64`、`arm64` | `agentluo-cpp-core`、`agentluo-cpp-audio` | `agentluo-cpp-live2d` |
| Arch / Arch Linux ARM（ALARM） | `x86_64`、`aarch64` | 同上 | 同上 |

Ubuntu 22.04 默认仓库不含 FFmpeg 5.1+，启用 `codec_ffmpeg` 需另行提供 FFmpeg 5.1+，不列为默认打包基线。`live2d` 包依赖同版本 `core`/`audio` 与中文字体（Debian/Ubuntu：`fonts-wqy-zenhei`；Arch：`wqy-zenhei`），不安装桌面/compositor。安装包不自动启用或启动这两个 voice unit。

| 用途 | 发行版安装路径 |
| --- | --- |
| host / 模块 | `/usr/bin/agentluo-cpp` / `/usr/lib/agentluo/modules` |
| profiles | `/usr/share/agentluo/profiles/voice-headless.json`、`/usr/share/agentluo/profiles/tspi3m-voice.json` |
| system / user unit | `/usr/lib/systemd/system/agentluo-voice.service` / `/usr/lib/systemd/user/agentluo-voice-session.service` |
| 图形启动器 | `/usr/lib/agentluo/voice-session`，由 `/bin/sh` 调用 |
| system 环境 / state / cache / runtime | `/etc/agentluo/agentluo.env` / `/var/lib/agentluo` / `/var/cache/agentluo` / `/run/agentluo` |
| user 环境 / state / cache / runtime | `~/.config/agentluo/voice.env` / `~/.local/share/agentluo-voice` / `~/.cache/agentluo-voice` / `$XDG_RUNTIME_DIR/agentluo-voice` |
| 指南副本 | `/usr/share/doc/agentluo-cpp-audio/voice-deployment.md`、`/usr/share/doc/agentluo-cpp-live2d/voice-deployment.md` |

unit、launcher 与指南由 Debian/Arch 打包规则安装；CMake 提供 profiles、二进制及模块，不单独完成服务部署。默认 `/usr/local` 或自定义 libdir 不能直接套用这些硬编码 `/usr` 的 unit/launcher；须以 `/usr` 前缀、`lib` 布局构建，或一致适配全部路径。

取得对应平台、架构且版本配套的本地包，在仅含本次安装包的目录选择一组执行。无屏只需 core/audio；首次安装示例：
```sh
sudo apt install ./agentluo-cpp-core_*.deb ./agentluo-cpp-audio_*.deb
```
图形模式将三个包放在同一事务安装：
```sh
sudo apt install ./agentluo-cpp-core_*.deb ./agentluo-cpp-audio_*.deb ./agentluo-cpp-live2d_*.deb
```
Arch/ALARM 无屏首次安装：
```sh
sudo pacman -U ./agentluo-cpp-core-*.pkg.tar.zst ./agentluo-cpp-audio-*.pkg.tar.zst
```
Arch/ALARM 图形模式或已装旧 live2d 的整套升级改用：
```sh
sudo pacman -U ./agentluo-cpp-core-*.pkg.tar.zst ./agentluo-cpp-audio-*.pkg.tar.zst ./agentluo-cpp-live2d-*.pkg.tar.zst
```
Debian/Ubuntu core 包的 postinst 会在安装时创建 `agentluo` 系统组和用户、加入可用的 `audio` 组，并准备系统配置、state、cache、runtime 目录；不需要手工运行 sysusers/tmpfiles 命令。

Arch/ALARM core 包提供 sysusers/tmpfiles 规则。安装所选组合后显式创建账号与目录：
```sh
sudo systemd-sysusers /usr/lib/sysusers.d/agentluo.conf
sudo systemd-tmpfiles --create /usr/lib/tmpfiles.d/agentluo.conf
```

从旧快照升级时先停止旧服务：`agentluo-voice.service` 已从 live2d 包移到 audio 包，其含义改为无屏常驻。Debian 的 audio 包声明 `Replaces` 接收旧文件所有权；Arch 上若已安装旧 live2d，须将同一构建的三个包一起升级，避免旧包继续持有同名 unit。需要带屏的设备改为下述 user unit。

## 3. 无屏 system 常驻部署

先在实际登录用户会话内停图形 voice，再用 sudo 停通用服务。纯无屏系统没有用户 manager 时无需伪造会话执行第一条，但须确认没有其他图形 host：
```sh
systemctl --user disable --now agentluo-voice-session
sudo systemctl disable --now agentluo
sudoedit /etc/agentluo/agentluo.env
```
环境文件按实际部署填写；私有 CA 改为系统用户可读的文件路径，不要关闭证书校验：
```ini
AGENTLUO_SERVER_URL=https://your-server.example
AGENTLUO_CA_FILE=/etc/ssl/certs/ca-certificates.crt
```
`AGENTLUO_SERVER_URL` 优先于 profile 并注入 auth；`AGENTLUO_CA_FILE` 提供 CA 覆盖。CLI 固定传入 `--profile`，不能用 `AGENTLUO_PROFILE` 替换。

确认 `agentluo` 能使用 ALSA `default` 采集/播放设备、`8721` 未被其他 host 占用，再执行：
```sh
sudo chown root:agentluo /etc/agentluo/agentluo.env
sudo chmod 0640 /etc/agentluo/agentluo.env
sudo systemctl daemon-reload
sudo systemctl enable --now agentluo-voice
sudo systemctl status agentluo-voice --no-pager
sudo journalctl -u agentluo-voice -b --no-pager
```
unit 挂到 `multi-user.target`，按 `network-online.target` 排序，不保证服务器可达或认证成功。system 数据路径由 unit 目录指令及显式 CLI 参数指定。

## 4. 已有桌面的 user 图形会话

先停 system voice 和通用服务，再在真实图形会话终端以登录用户操作，不以 root 伪造显示环境：
```sh
sudo systemctl disable --now agentluo-voice agentluo
mkdir -p ~/.config/agentluo
chmod 0700 ~/.config/agentluo
```
从真实会话导入其已经设置的变量。Wayland 选择：
```sh
systemctl --user import-environment XDG_RUNTIME_DIR WAYLAND_DISPLAY
```
本地 X11 选择下面一组；保留会话实际授权路径，未设置时使用标准 `~/.Xauthority`，该文件必须可读：
```sh
export XAUTHORITY="${XAUTHORITY:-$HOME/.Xauthority}"
systemctl --user import-environment XDG_RUNTIME_DIR DISPLAY XAUTHORITY
```
用编辑器创建或修改 `~/.config/agentluo/voice.env`，保留有效既有配置。Wayland 示例如下；X11 改为 `SDL_VIDEODRIVER=x11`，并替换服务器地址和所需 CA：
```ini
SDL_VIDEODRIVER=wayland
AGENTLUO_SERVER_URL=https://your-server.example
AGENTLUO_CA_FILE=/etc/ssl/certs/ca-certificates.crt
```
```sh
chmod 0600 ~/.config/agentluo/voice.env
systemctl --user daemon-reload
systemctl --user enable --now agentluo-voice-session
systemctl --user status agentluo-voice-session --no-pager
journalctl --user -u agentluo-voice-session -b --no-pager
```
服务关联 `graphical-session.target`，后续登录自动拉起取决于会话集成，不要手工启动该 target。仅有 `graphical.target` 不保证 socket 存在。Wayland 要求可读写 socket；X11 接受本地 `DISPLAY=:N` 或 `unix:N`、对应 `/tmp/.X11-unix/XN` socket 和可读 `XAUTHORITY`；不支持远程 X11。

实际图形用户还须能使用 ALSA `default` 与所需的 GPU render node。权限可以来自有效 logind 会话的 ACL，或目标机实际存在的 audio/render 等组；桌面通过音频服务器使用 ALSA 时，须配置相应 ALSA 插件。包不会替任意登录用户加组，也不强装 PipeWire/PulseAudio。

user unit 通过已支持的 `AGENTLUO_DATA_DIR`、`AGENTLUO_CACHE_DIR`、`AGENTLUO_RUNTIME_DIR` 指向表中路径。两种模式 state 独立，凭据和配对不会自动迁移；切换后须安排配对或受控数据迁移。

模型为相对路径 `assets/model/model.model3.json`，不保证随包安装。部署者须准备实际模型并解决路径/工作目录配置；显示预检通过不代表模型可加载或 GLES 渲染成功。

## 5. 无桌面 kiosk 的 compositor 前提

kiosk 不要求完整桌面，但部署者须提供与 voice 同用户运行的 Wayland compositor user unit，处理 logind、seat、DRM/input 访问及目标板实际需要的 audio/video/render 组或 ACL，不能用盲目加组替代权限分析。

假设自备 compositor unit 为 `weston.service`，可添加下列 drop-in。该服务不是本包提供，名称须匹配实际部署；仅在此文件不存在时创建，已有文件应合并而非覆盖：
```sh
mkdir -p ~/.config/systemd/user/agentluo-voice-session.service.d
cat > ~/.config/systemd/user/agentluo-voice-session.service.d/compositor.conf <<'EOF'
[Unit]
Requires=weston.service
After=weston.service
EOF
systemctl --user daemon-reload
systemctl --user start weston.service
```
`After=` 仅保证顺序，不保证 socket 就绪。先确认真实 socket 就绪，再从 compositor 用户的真实环境导入 `XDG_RUNTIME_DIR`、`WAYLAND_DISPLAY`，按第 4 节配置并启动 voice。

未准备 compositor 就选 headless；明确拒绝 `SDL_VIDEODRIVER=kmsdrm`，不承诺裸 KMSDRM 直连。不要用空/无关 profile、`xhost` 放宽授权或伪造 socket 绕过检查。

## 6. 跳过、退出与恢复

| 情况 | 行为与处理 |
| --- | --- |
| `ExecCondition --check` 缺图形或配置不受支持，打印原因并退出 `1` | skip，不启动 host，不因该结果 restart；先修环境或选择 headless |
| 条件通过后，启动器 `--run` 复检显示丢失，退出 `78` | `RestartPreventExitStatus=78` 阻止重启；不是 host 运行期所有显示故障的检测保证 |
| 其他失败 | `Restart=on-failure`，间隔 10 秒；连续短时错误可触发限流 |

两个 unit 均为 `StartLimitBurst=3` / `StartLimitIntervalSec=120`：120 秒窗口内的速率限制，不是永久累计只能启动三次。修好环境、权限、配置或资源后，选择对应模式清除失败状态并重启：
```sh
sudo systemctl reset-failed agentluo-voice
sudo systemctl restart agentluo-voice
```
图形模式先在正确用户会话重新导入显示环境，再执行：
```sh
systemctl --user reset-failed agentluo-voice-session
systemctl --user restart agentluo-voice-session
```

如需运行期失败也完全不自动重试，可通过对应 unit 的管理员 drop-in 设置 `[Service]` 下的 `Restart=no`；不要通过放宽 socket 授权或跳过图形预检改变失败行为。

**验收边界**：WSL Arch Linux x86_64 已通过 C++ 编译、53 项 CTest（含 `voice_deployment` 契约与 Unix socket 预检）及 ELF 闭包校验，但真实目标板的 systemd 服务运行、真实显示、Live2D 模型、ALSA 音频与 GLES 渲染仍待真机验收。验收时须核查日志、配对/认证、聊天与 SQLite 持久化、采集播放、通话、编解码和历史回放，图形模式另查模型加载与真实显示，不能仅以 unit 为 `active` 判定完成。
