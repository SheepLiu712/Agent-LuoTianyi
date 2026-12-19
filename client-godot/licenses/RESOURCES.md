# 资源来源

本工程复用本仓库 `client/res/live2d/models/luo`、`client/res/live2d/backgrounds/bg2.jpg`、`client/res/gui/user_icon.png` 及 `client/config/live2d_interface_config.json`，基线 `79ae2c0`，不修改旧端资源。

应用图标复用 `client/res/gui/icon.svg` 与 `icon.ico`，对应Godot的`assets/ui/app_icon.svg`和`app_icon.ico`，内容保持逐字节一致。

`assets/ui/login_portrait.png`由同一Live2D模型在normal表情、双眼睁开、视线居中状态下离线渲染生成（800×800透明画面，截取头部(125,40)至(675,530)，等比缩至384×342并透明留白到384×384）；仅作为登录静态头像，不改变模型许可。SHA-256：`27fe9011b3de3c4e302f8629330727ca76c9c8a610237eea278ac4420441a8df`。

`assets/ui/tianyi_icon.png` 与 `assets/ui/chat_agent_icon.png` 从 Python 客户端同名资源同步（#469 版本）：把 `client/res/gui/tianyi_icon.png`（512×512）和 `client/res/gui/chat_agent_icon.png`（800×800）分别等比缩放到 256×256 透明画布，保留 PNG 透明通道和圆形遮罩安全区，未重新绘制。`tianyi_icon.png` 用于主头像与资料页默认头像；`chat_agent_icon.png` 用于聊天与动态的默认角色头像，其内容与 `app/assets/images/icon.png` 逐字节一致，即应用图标/Logo。旧派生脚本 `scripts/build_tianyi_icon.gd` 不再生成该资源。SHA-256：`assets/ui/tianyi_icon.png` `d48bf3eb4e1a4c1c2bfeb31e894f8b78d7639f3c6153f434d9d6da7034598146`；`assets/ui/chat_agent_icon.png` `b9b2c0b1c8f6e2527799ecdd57a54b71831fd3f5d34664a4417f659d1d118e1a`。

`tianyi_icon.png` 的角色形象沿用洛天依 Live2D 模型许可（火爆鸡王发布，非商业用途免费使用）；`chat_agent_icon.png` 属于项目 Logo 资源，按仓库 `README.md`「关于 AI 生成内容的声明」第 3 项，使用网络公开免费资源且非 AI 生成。MIT 许可证仅覆盖代码，不改变素材的使用条件。

模型来源及用途说明见仓库 `client/README.md`「关于 AI 生成内容的声明」第 3 项：火爆鸡王发布的洛天依 Live2D 模型，非商业用途免费使用。背景及 Logo 沿用原项目声明，不因程序使用 MIT 许可证而改变素材的使用条件。

gd_cubism 为非官方插件，版本 v0.9.1，源码 https://github.com/MizunagiKB/gd_cubism ，commit `60e9c61ed20d08ec19b2cb80fb492ce6344927c6`。本地编译的 Windows x64 release 动态库用于编辑器和导出包。

附带 Cubism SDK、Core、NOTICE、gd_cubism 及 godot-cpp 的原始许可说明；分发时保留这些文件。
