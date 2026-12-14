/**
 * 依赖 ImGui 绘制列表与标准数学库，按统一矢量坐标绘制图标及状态指示点。
 */
#include <string>
#include <cmath>
#include <ui_shell/ui_icons.hpp>
#include <vector>

namespace agentluo::ui_shell {
namespace {

constexpr float kPi = 3.14159265358979323846f;

struct IconCanvas {
    ImDrawList* draw_;
    ImVec2 origin_;
    float scale_;
    ImU32 color_;
    float stroke_;

    ImVec2 point(float x, float y) const {
        return ImVec2(origin_.x + x * scale_, origin_.y + y * scale_);
    }
    float scaled_length(float value) const {
        return value * scale_;
    }

    void line(float x1, float y1, float x2, float y2) const {
        draw_->AddLine(point(x1, y1), point(x2, y2), color_, stroke_);
    }
    void circle(float center_x, float center_y, float radius, int segments = 20) const {
        draw_->AddCircle(point(center_x, center_y), scaled_length(radius), color_, segments, stroke_);
    }
    void circle_filled(float center_x, float center_y, float radius, int segments = 16) const {
        draw_->AddCircleFilled(point(center_x, center_y), scaled_length(radius), color_, segments);
    }
    void rect(float x1, float y1, float x2, float y2, float rounding = 0.f) const {
        draw_->AddRect(point(x1, y1), point(x2, y2), color_, scaled_length(rounding), 0, stroke_);
    }
    void polyline(const std::vector<ImVec2>& points, bool closed = false) const {
        std::vector<ImVec2> mapped;
        mapped.reserve(points.size());
        for (const auto& point_value : points)
            mapped.push_back(point(point_value.x, point_value.y));
        draw_->AddPolyline(mapped.data(),
                           static_cast<int>(mapped.size()),
                           color_,
                           closed ? ImDrawFlags_Closed : ImDrawFlags_None,
                           stroke_);
    }
    void arc(float center_x, float center_y, float radius, float angle_min, float angle_max, int segments = 16) const {
        draw_->PathClear();
        draw_->PathArcTo(point(center_x, center_y), scaled_length(radius), angle_min, angle_max, segments);
        draw_->PathStroke(color_, ImDrawFlags_None, stroke_);
    }
};

} // 匿名命名空间

void draw_status_dot(ImDrawList* draw, ImVec2 center, float radius, ImU32 color, bool filled) {
    if (!draw)
        return;
    if (filled)
        draw->AddCircleFilled(center, radius, color, 16);
    else
        draw->AddCircle(center, radius, color, 16, 1.5f);
}

namespace {
void draw_chat_icon(const IconCanvas& canvas) {

    // 对话气泡：圆弧加左下尾部。
    canvas.arc(12.f, 11.5f, 8.f, -0.78f * kPi, 0.62f * kPi, 22);
    canvas.polyline({{6.4f, 17.2f}, {4.f, 20.f}, {9.2f, 19.0f}}, false);
    canvas.circle_filled(9.2f, 11.5f, 1.0f);
    canvas.circle_filled(12.f, 11.5f, 1.0f);
    canvas.circle_filled(14.8f, 11.5f, 1.0f);
}
void draw_dynamics_icon(const IconCanvas& canvas) {

    // 同心圆环/轨道（类似 @ 的动态图标）。
    canvas.circle(12.f, 12.f, 3.6f, 20);
    canvas.arc(12.f, 12.f, 8.5f, -0.95f * kPi, 0.42f * kPi, 24);
    canvas.arc(18.0f, 13.5f, 2.5f, 0.f, kPi, 12);
    canvas.line(15.6f, 12.f, 15.6f, 13.5f);
    canvas.line(20.5f, 12.f, 20.5f, 13.5f);
}
void draw_settings_icon(const IconCanvas& canvas) {

    // 齿轮：内圆 + 外环 + 8 个径向齿。
    canvas.circle(12.f, 12.f, 3.1f, 18);
    canvas.circle(12.f, 12.f, 6.8f, 22);
    for (int i = 0; i < 8; ++i) {
        const float angle = static_cast<float>(i) * (kPi * 0.25f);
        const float cosine = std::cos(angle), sine = std::sin(angle);
        canvas.line(12.f + cosine * 6.8f, 12.f + sine * 6.8f, 12.f + cosine * 9.6f, 12.f + sine * 9.6f);
    }
}
void draw_timer_icon(const IconCanvas& canvas) {

    // 秒表：表盘 + 顶冠 + 侧按钮 + 指针。
    canvas.circle(12.f, 13.2f, 7.6f, 24);
    canvas.line(9.5f, 3.f, 14.5f, 3.f);
    canvas.line(12.f, 3.f, 12.f, 5.6f);
    canvas.line(17.4f, 7.4f, 19.2f, 5.6f);
    canvas.line(12.f, 13.2f, 12.f, 9.0f);
    canvas.line(12.f, 13.2f, 15.2f, 14.8f);
}
void draw_music_icon(const IconCanvas& canvas) {

    // 带连桁的八分音符。
    canvas.circle(7.2f, 17.5f, 2.4f, 16);
    canvas.circle(16.8f, 15.8f, 2.4f, 16);
    canvas.line(9.6f, 17.5f, 9.6f, 6.2f);
    canvas.line(19.2f, 15.8f, 19.2f, 4.5f);
    canvas.line(9.6f, 6.2f, 19.2f, 4.5f);
    canvas.line(9.6f, 9.2f, 19.2f, 7.5f);
}
void draw_sun_icon(const IconCanvas& canvas) {

    // 太阳：中心圆盘 + 8 条短光芒。
    canvas.circle(12.f, 12.f, 4.3f, 20);
    for (int i = 0; i < 8; ++i) {
        const float angle = static_cast<float>(i) * (kPi * 0.25f);
        const float cosine = std::cos(angle), sine = std::sin(angle);
        canvas.line(12.f + cosine * 7.2f, 12.f + sine * 7.2f, 12.f + cosine * 9.8f, 12.f + sine * 9.8f);
    }
}
void draw_moon_icon(const IconCanvas& canvas) {

    // 弯月。
    canvas.arc(12.2f, 12.f, 7.8f, -0.35f * kPi, 1.35f * kPi, 22);
    canvas.arc(15.6f, 9.4f, 5.6f, 0.35f * kPi, 1.15f * kPi, 16);
}
void draw_user_icon(const IconCanvas& canvas) {

    // 头部与肩部。
    canvas.circle(12.f, 8.2f, 3.7f, 20);
    canvas.arc(12.f, 22.5f, 8.2f, 1.18f * kPi, 1.82f * kPi, 18);
}
void draw_health_icon(const IconCanvas& canvas) {

    // 心跳/脉搏线。
    canvas.polyline(
        {{2.8f, 12.5f}, {6.8f, 12.5f}, {9.2f, 6.2f}, {12.4f, 18.2f}, {15.2f, 9.8f}, {17.2f, 12.5f}, {21.2f, 12.5f}},
        false);
}
void draw_clock_icon(const IconCanvas& canvas) {

    // 指针时钟。
    canvas.circle(12.f, 12.f, 8.5f, 24);
    canvas.line(12.f, 12.f, 12.f, 7.2f);
    canvas.line(12.f, 12.f, 15.6f, 14.0f);
}
void draw_close_icon(const IconCanvas& canvas) {

    // 清晰的 X 形。
    canvas.line(6.5f, 6.5f, 17.5f, 17.5f);
    canvas.line(17.5f, 6.5f, 6.5f, 17.5f);
}
void draw_code_icon(const IconCanvas& canvas) {

    // 花括号 { }。
    canvas.polyline({{9.2f, 5.f}, {7.0f, 5.f}, {7.0f, 10.2f}, {5.0f, 12.f}, {7.0f, 13.8f}, {7.0f, 19.f}, {9.2f, 19.f}},
                    false);
    canvas.polyline(
        {{14.8f, 5.f}, {17.0f, 5.f}, {17.0f, 10.2f}, {19.0f, 12.f}, {17.0f, 13.8f}, {17.0f, 19.f}, {14.8f, 19.f}},
        false);
}
void draw_reset_icon(const IconCanvas& canvas) {

    // 逆时针刷新箭头。
    canvas.arc(12.f, 12.f, 7.8f, -0.78f * kPi, 0.85f * kPi, 22);
    canvas.polyline({{5.2f, 4.8f}, {5.2f, 9.2f}, {9.6f, 9.2f}}, false);
}
void draw_play_icon(const IconCanvas& canvas) {

    // 播放三角形。
    canvas.polyline({{8.f, 5.8f}, {18.5f, 12.f}, {8.f, 18.2f}}, true);
}
void draw_image_icon(const IconCanvas& canvas) {

    // 带边框的山与太阳。
    canvas.rect(3.5f, 4.5f, 20.5f, 19.5f, 2.2f);
    canvas.circle(8.8f, 9.5f, 1.7f, 14);
    canvas.polyline({{4.2f, 18.5f}, {10.5f, 12.5f}, {14.5f, 16.2f}, {17.0f, 13.8f}, {20.0f, 17.5f}}, false);
}
void draw_send_icon(const IconCanvas& canvas) {

    // 纸飞机。
    canvas.polyline({{20.5f, 3.8f}, {13.6f, 20.2f}, {10.2f, 13.8f}, {3.8f, 10.4f}}, true);
    canvas.line(20.5f, 3.8f, 10.2f, 13.8f);
}
void draw_fallback_icon(const IconCanvas& canvas) {

    // 未知图标 ID 使用简洁圆角方框兜底（绝不直接输出原始字符串）。
    canvas.rect(4.5f, 4.5f, 19.5f, 19.5f, 3.f);
    canvas.circle_filled(12.f, 12.f, 2.f);
}
} // 匿名命名空间
void draw_icon(ImDrawList* draw, const std::string& name, ImVec2 center, float size, ImU32 color, float stroke) {
    if (!draw || size <= 0.f)
        return;
    const IconCanvas canvas{draw, ImVec2(center.x - size * 0.5f, center.y - size * 0.5f), size / 24.f, color, stroke};

    if (name == "chat") {
        draw_chat_icon(canvas);
    } else if (name == "dynamics") {
        draw_dynamics_icon(canvas);
    } else if (name == "settings") {
        draw_settings_icon(canvas);
    } else if (name == "timer") {
        draw_timer_icon(canvas);
    } else if (name == "music") {
        draw_music_icon(canvas);
    } else if (name == "sun") {
        draw_sun_icon(canvas);
    } else if (name == "moon") {
        draw_moon_icon(canvas);
    } else if (name == "user") {
        draw_user_icon(canvas);
    } else if (name == "health") {
        draw_health_icon(canvas);
    } else if (name == "clock") {
        draw_clock_icon(canvas);
    } else if (name == "close") {
        draw_close_icon(canvas);
    } else if (name == "code") {
        draw_code_icon(canvas);
    } else if (name == "reset") {
        draw_reset_icon(canvas);
    } else if (name == "play") {
        draw_play_icon(canvas);
    } else if (name == "image") {
        draw_image_icon(canvas);
    } else if (name == "send") {
        draw_send_icon(canvas);
    } else {
        draw_fallback_icon(canvas);
    }
}

} // 命名空间 agentluo::ui_shell
