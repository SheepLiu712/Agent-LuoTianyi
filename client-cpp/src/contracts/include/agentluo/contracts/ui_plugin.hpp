#pragma once
#include <agentluo/contracts/ui_layout.hpp>
#include <functional>
#include <string>
#include <vector>

namespace agentluo {
using UiActionHandler = std::function<void(const std::string& action_id, const Json& payload)>;
struct UiPluginDescriptor {
    std::string plugin_id, title, icon;
    UiSlot slot{UiSlot::DockDrawer};
    int order{100};
    bool default_visible{true}, allow_hide{true}, hero{false};
    std::string source{"native"};
    std::vector<std::string> required_services, optional_services;
    std::function<std::string()> badge_provider, hud_text_provider;
    std::function<Json()> schema_provider;
    UiActionHandler on_action;
    std::function<void()> on_activate;
    std::function<void(const Json& theme_tokens, float width, float height)> custom_draw;
};
// 声明式动作通过路由分发，不将 shell 绑定到任何后端。
struct UiPluginActionEvent {
    static constexpr const char* kEventId = "agentluo.ui_plugin_action.v1";
    std::string plugin_id, action_id;
    Json payload = Json::object();
};
}
