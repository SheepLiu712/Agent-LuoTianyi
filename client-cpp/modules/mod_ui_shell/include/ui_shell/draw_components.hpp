/**
 * 依赖模块内主题、ImGui 作用域与矢量图标，提供卡片、按钮配色和真实音量/回放波形绘制。
 * 仅由图形线程的绘制入口调用；组件不读取服务、不分发动作、不管理图形上下文。
 */
#pragma once

#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <string>
#include <algorithm>
#include <array>
#include <cmath>
#include <optional>
#include <ui_shell/imgui_scope.hpp>
#include <ui_shell/theme.hpp>

namespace agentluo::ui_shell::detail {
inline constexpr float kAudioLevelThreshold = 0.02f;
inline constexpr float kWaveShapeFloor = 0.35f;
inline constexpr float kWaveShapeRange = 0.65f;
inline constexpr float kWaveShapeStep = 0.55f;
inline constexpr int kCallBarCount = 20;
inline constexpr float kCallIdleAmplitude = 0.15f;
inline constexpr float kVoiceIdleAmplitude = 0.12f;

class ButtonColors {
  public:
    ButtonColors(const UiTheme& theme, const char* background, const char* ink, const char* hover = nullptr)
        : background_(ImGuiCol_Button, theme.color(background)), ink_(ImGuiCol_Text, theme.color(ink)) {
        if (hover) {
            hover_.emplace(ImGuiCol_ButtonHovered, theme.color(hover));
        }
    }

  private:
    ColorScope background_;
    ColorScope ink_;
    std::optional<ColorScope> hover_;
};

struct ItemBounds {
    ImVec2 minimum;
    ImVec2 maximum;
};

inline ItemBounds draw_card_surface(const UiTheme& theme, ImVec2 size_px) {
    ImGui::Dummy(size_px);
    const ItemBounds bounds{ImGui::GetItemRectMin(), ImGui::GetItemRectMax()};
    auto* draw = ImGui::GetWindowDrawList();
    const float rounding_px = theme.metric("card_rounding");
    draw->AddRectFilled(bounds.minimum, bounds.maximum, ImGui::GetColorU32(theme.color("surface")), rounding_px);
    draw->AddRect(bounds.minimum,
                  bounds.maximum,
                  ImGui::GetColorU32(theme.color("border")),
                  rounding_px,
                  0,
                  theme.metric("border_width"));
    return bounds;
}

void draw_pairing_card(const UiTheme& theme, const Json& pairing, bool voice);

inline float playback_level(const Json& snapshot) {
    return std::clamp(snapshot.value("live2d", Json::object()).value("mouth", 0.f), 0.f, 1.f);
}

struct LevelWaveform {
    ImVec2 origin_px;
    int bar_count;
    float bar_step_px;
    float bar_width_px;
    float height_px;
    float rounding_px;
    float idle_amplitude;
    int center_bar{};
    bool centered_y{};
};

inline void draw_level_waveform(const UiTheme& theme, const LevelWaveform& waveform, float level, bool speaking) {
    auto* draw = ImGui::GetWindowDrawList();
    for (int i = 0; i < waveform.bar_count; ++i) {
        const float shape =
            kWaveShapeFloor + kWaveShapeRange * std::abs(std::sin(static_cast<float>(i) * kWaveShapeStep));
        const float amplitude = speaking ? level * shape : waveform.idle_amplitude;
        const float bar_height_px = waveform.height_px * amplitude;
        const float left_px = waveform.origin_px.x + (i - waveform.center_bar) * waveform.bar_step_px;
        const float top_px = waveform.centered_y ? waveform.origin_px.y - bar_height_px * 0.5f
                                                 : waveform.origin_px.y + (waveform.height_px - bar_height_px) * 0.5f;
        const float bottom_px = waveform.centered_y
                                    ? waveform.origin_px.y + bar_height_px * 0.5f
                                    : waveform.origin_px.y + (waveform.height_px + bar_height_px) * 0.5f;
        draw->AddRectFilled(ImVec2(left_px, top_px),
                            ImVec2(left_px + waveform.bar_width_px, bottom_px),
                            ImGui::GetColorU32(theme.color("accent")),
                            waveform.rounding_px);
    }
}

inline void draw_replay_waveform(const UiTheme& theme, const Json& snapshot, const std::string& uuid, float height_px) {
    const auto replay = snapshot.value("replay", Json::object());
    const bool playing = replay.value("message_uuid", "") == uuid && replay.value("state", "idle") == "playing";
    const double duration_ms = replay.value("duration_ms", 0.0);
    const float ratio = playing && duration_ms > 0
                            ? static_cast<float>(std::clamp(replay.value("progress_ms", 0.0) / duration_ms, 0.0, 1.0))
                            : 0.f;
    static constexpr std::array<float, 10> kBarHeightsPx{6, 12, 9, 15, 7, 13, 10, 14, 8, 6};
    const auto origin_px = ImGui::GetCursorScreenPos();
    auto* draw = ImGui::GetWindowDrawList();
    for (std::size_t i = 0; i < kBarHeightsPx.size(); ++i) {
        const float left_px = origin_px.x + i * 5.f;
        const float bar_height_px = kBarHeightsPx[i];
        const bool played = static_cast<float>(i) / 10.f < ratio;
        draw->AddRectFilled(ImVec2(left_px, origin_px.y + (height_px - bar_height_px) * 0.5f),
                            ImVec2(left_px + 2.5f, origin_px.y + (height_px + bar_height_px) * 0.5f),
                            ImGui::GetColorU32(theme.color(played ? "accent" : "border2")),
                            1.f);
    }
    ImGui::Dummy(ImVec2(52.f, height_px));
}
} // 命名空间 agentluo::ui_shell::detail
