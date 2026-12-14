/**
 * 依赖内核值类型与公共 UI 契约，声明快照桥接、插件入口和声明式组件构造。
 */
#pragma once
#include <agentluo/contracts/ui_shell.hpp>
#include <agentluo/contracts/ui_layout.hpp>
#include <agentluo/contracts/ui_plugin.hpp>
#include <agentluo/contracts/json.hpp>
#include <functional>
#include <string>
#include <utility>
#include <vector>
#include <agentluo/kernel/module.hpp>
#include <algorithm>
#include <memory>
#include <tuple>

namespace agentluo::ui_shell::builtin {
// 仅传递值快照并以非阻塞方式提交。插件均不感知 UiShellController、
// ModuleManager、SDL 或后端实现。回调以弱引用捕获所有者。
struct UiAppBridge {
    std::function<Json()> snapshot;
    std::function<bool(const std::string&)> has_service;
    UiActionHandler submit;
    std::function<Json()> layout, plugins;
    std::function<std::string()> theme;
};
using Bridge = std::shared_ptr<const UiAppBridge>;
UiPluginDescriptor descriptor(
    Bridge bridge, std::string id, std::string title, UiSlot slot, int order, std::vector<std::string> required = {});
std::vector<std::string> register_all(IUiShellService& shell, Bridge bridge);
void register_hud(IUiShellService&, Bridge);
void register_chat(IUiShellService&, Bridge);
void register_call(IUiShellService&, Bridge);
void register_dynamics(IUiShellService&, Bridge);
void register_auth(IUiShellService&, Bridge);
void register_sensors(IUiShellService&, Bridge);
void register_settings(IUiShellService&, Bridge);
void register_stage(IUiShellService&, Bridge);

inline bool logged_in(const Json& snapshot) {
    if (snapshot.contains("logged_in"))
        return snapshot.at("logged_in").get<bool>();
    const auto user = snapshot.value("user_id", std::string{});
    return !user.empty() && user != "登录";
}

inline Json text(std::string value) {
    return {{"type", "text"}, {"text", std::move(value)}};
}
inline Json button(std::string label, std::string action, Json payload = Json::object()) {
    return {{"type", "button"},
            {"label", std::move(label)},
            {"action", std::move(action)},
            {"payload", std::move(payload)}};
}
inline Json field(std::string id, std::string label, std::string value = {}, bool secret = false) {
    return {{"id", std::move(id)}, {"label", std::move(label)}, {"value", std::move(value)}, {"secret", secret}};
}
inline Json form(std::string id, std::string label, std::string action, Json fields, Json payload = Json::object()) {
    return {{"type", "kv_form"},
            {"id", std::move(id)},
            {"button", std::move(label)},
            {"action", std::move(action)},
            {"fields", std::move(fields)},
            {"payload", std::move(payload)}};
}
inline Json card(std::string id, std::string title, Json blocks) {
    return {{"type", "card"}, {"id", std::move(id)}, {"title", std::move(title)}, {"blocks", std::move(blocks)}};
}
inline Json toggle(std::string id, std::string label, bool on, std::string action, Json payload = Json::object()) {
    return {{"type", "switch"},
            {"id", std::move(id)},
            {"label", std::move(label)},
            {"on", on},
            {"action", std::move(action)},
            {"payload", std::move(payload)}};
}
} // 命名空间 agentluo::ui_shell::builtin
