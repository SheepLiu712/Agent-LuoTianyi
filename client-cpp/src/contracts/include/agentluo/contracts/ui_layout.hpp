#pragma once
#include <agentluo/contracts/json.hpp>
#include <cmath>
#include <initializer_list>
#include <stdexcept>
#include <string>
#include <utility>

namespace agentluo {
enum class UiSlot {
    HudLeft,
    HudRight,
    DockDrawer,
    DockOverlay,
    Overlay,
    Modal,
    StageWidget
};

inline const char* ui_slot_name(UiSlot slot) {
    switch (slot) {
    case UiSlot::HudLeft:
        return "hud_left";
    case UiSlot::HudRight:
        return "hud_right";
    case UiSlot::DockDrawer:
        return "dock_drawer";
    case UiSlot::DockOverlay:
        return "dock_overlay";
    case UiSlot::Overlay:
        return "overlay";
    case UiSlot::Modal:
        return "modal";
    case UiSlot::StageWidget:
        return "stage_widget";
    }
    throw std::invalid_argument("invalid UI slot");
}
inline UiSlot ui_slot_from_name(const std::string& name) {
    for (auto slot : {UiSlot::HudLeft,
                      UiSlot::HudRight,
                      UiSlot::DockDrawer,
                      UiSlot::DockOverlay,
                      UiSlot::Overlay,
                      UiSlot::Modal,
                      UiSlot::StageWidget})
        if (name == ui_slot_name(slot))
            return slot;
    throw std::invalid_argument("unknown UI slot: " + name);
}
inline void to_json(Json& json, UiSlot slot) {
    json = ui_slot_name(slot);
}
inline void from_json(const Json& json, UiSlot& slot) {
    slot = ui_slot_from_name(json.get<std::string>());
}

struct UiLayoutConfig {
    std::string dock_position{"left"}, drawer_side{"right"};
    double drawer_width_ratio{0.48}, stage_scale{1.0}, stage_offset_x{}, stage_offset_y{};
    bool drawer_dodge_stage{true}, auto_theme_from_light_sensor{true};
    double light_sensor_dark_threshold_lux{80.0};
    // 语音优先的嵌入式布局：内容停靠短边，舞台保留
    // 其余空间，导航可选。"voice" 隐藏所有导航入口。
    double voice_content_max_ratio{0.4};
    std::string layout_mode{"rail"};
    std::string navigation{"dock"};
};
inline void to_json(Json& json, const UiLayoutConfig& v) {
    json = {{"dock_position", v.dock_position},
            {"drawer_side", v.drawer_side},
            {"drawer_width_ratio", v.drawer_width_ratio},
            {"stage_scale", v.stage_scale},
            {"stage_offset_x", v.stage_offset_x},
            {"stage_offset_y", v.stage_offset_y},
            {"drawer_dodge_stage", v.drawer_dodge_stage},
            {"auto_theme_from_light_sensor", v.auto_theme_from_light_sensor},
            {"light_sensor_dark_threshold_lux", v.light_sensor_dark_threshold_lux},
            {"voice_content_max_ratio", v.voice_content_max_ratio},
            {"layout_mode", v.layout_mode},
            {"navigation", v.navigation}};
}
// 部分更新保留未指定字段。无效输入绝不修改 v。
inline void from_json(const Json& json, UiLayoutConfig& v) {
    if (!json.is_object())
        throw std::invalid_argument("UI layout must be an object");
    auto n = v;
    n.dock_position = json.value("dock_position", n.dock_position);
    n.drawer_side = json.value("drawer_side", n.drawer_side);
    n.drawer_width_ratio = json.value("drawer_width_ratio", n.drawer_width_ratio);
    n.stage_scale = json.value("stage_scale", n.stage_scale);
    n.stage_offset_x = json.value("stage_offset_x", n.stage_offset_x);
    n.stage_offset_y = json.value("stage_offset_y", n.stage_offset_y);
    n.drawer_dodge_stage = json.value("drawer_dodge_stage", n.drawer_dodge_stage);
    n.auto_theme_from_light_sensor = json.value("auto_theme_from_light_sensor", n.auto_theme_from_light_sensor);
    n.light_sensor_dark_threshold_lux =
        json.value("light_sensor_dark_threshold_lux", n.light_sensor_dark_threshold_lux);
    n.voice_content_max_ratio = json.value("voice_content_max_ratio", n.voice_content_max_ratio);
    n.layout_mode = json.value("layout_mode", n.layout_mode);
    n.navigation = json.value("navigation", n.navigation);
    if ((n.dock_position != "left" && n.dock_position != "right" && n.dock_position != "top" &&
         n.dock_position != "bottom") ||
        (n.drawer_side != "left" && n.drawer_side != "right") ||
        (n.layout_mode != "rail" && n.layout_mode != "voice") || (n.navigation != "dock" && n.navigation != "none") ||
        !std::isfinite(n.voice_content_max_ratio) || n.voice_content_max_ratio <= 0 || n.voice_content_max_ratio > 0.5 ||
        !std::isfinite(n.drawer_width_ratio) || n.drawer_width_ratio < 0.32 || n.drawer_width_ratio > 0.56 ||
        !std::isfinite(n.stage_scale) || n.stage_scale <= 0 || n.stage_scale > 4 || !std::isfinite(n.stage_offset_x) ||
        std::abs(n.stage_offset_x) > 100000 || !std::isfinite(n.stage_offset_y) ||
        std::abs(n.stage_offset_y) > 100000 || !std::isfinite(n.light_sensor_dark_threshold_lux) ||
        n.light_sensor_dark_threshold_lux < 0)
        throw std::invalid_argument("invalid UI layout value");
    v = std::move(n);
}
}
