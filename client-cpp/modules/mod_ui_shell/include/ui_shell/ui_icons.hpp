/**
 * 依赖 ImGui 与标准字符串，声明模块内统一线条图标及状态指示点绘制接口。
 */
#pragma once
#include <imgui.h>
#include <string>

namespace agentluo::ui_shell {

// 在 `size x size` 框内，以 `center` 为中心绘制清晰的扁平线条矢量图标。
// 遵循 desktop-layout-optimization.html 的 24x24、1.7px 描边风格。
void draw_icon(
    ImDrawList* draw, const std::string& name, ImVec2 center, float size_px, ImU32 color, float stroke_px = 1.7f);

// 绘制扁平状态指示点（实心圆，描边模式下为空心圆环）。
void draw_status_dot(ImDrawList* draw, ImVec2 center, float radius, ImU32 color, bool filled = true);

} // 命名空间 agentluo::ui_shell
