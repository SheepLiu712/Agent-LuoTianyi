/**
 * 依赖模块内桥接与公共 UI 描述符，统一注册内置插件并撤销失败的部分注册。
 */
#include <agentluo/contracts/ui_shell.hpp>
#include <agentluo/contracts/ui_layout.hpp>
#include <agentluo/contracts/ui_plugin.hpp>
#include <string>
#include <utility>
#include <vector>
#include "builtin_plugins.hpp"
#include <set>

namespace agentluo::ui_shell::builtin {
UiPluginDescriptor descriptor(
    Bridge bridge, std::string id, std::string title, UiSlot slot, int order, std::vector<std::string> required) {
    UiPluginDescriptor plugin;
    plugin.plugin_id = std::move(id);
    plugin.title = std::move(title);
    plugin.slot = slot;
    plugin.order = order;
    plugin.source = "builtin";
    plugin.required_services = std::move(required);
    plugin.on_action = bridge->submit;
    return plugin;
}
std::vector<std::string> register_all(IUiShellService& shell, Bridge bridge) {
    std::set<std::string> previous;
    for (const auto& plugin : shell.list_plugins())
        previous.insert(plugin.at("plugin_id").get<std::string>());
    // 各翻译单元拥有自己的描述符和状态。部分注册也要回滚，
    // 确保启动失败后不会遗留可调用的原生闭包。
    try {
        register_hud(shell, bridge);
        register_chat(shell, bridge);
        register_call(shell, bridge);
        register_dynamics(shell, bridge);
        register_auth(shell, bridge);
        register_sensors(shell, bridge);
        register_settings(shell, bridge);
        register_stage(shell, bridge);
    } catch (...) {
        for (const auto& plugin : shell.list_plugins())
            if (!previous.contains(plugin.at("plugin_id").get<std::string>()) &&
                plugin.value("source", "") == "builtin")
                shell.unregister_plugin(plugin.at("plugin_id").get<std::string>());
        throw;
    }
    std::vector<std::string> plugin_ids;
    for (const auto& plugin : shell.list_plugins())
        if (!previous.contains(plugin.at("plugin_id").get<std::string>()) && plugin.value("source", "") == "builtin")
            plugin_ids.push_back(plugin.at("plugin_id").get<std::string>());
    return plugin_ids;
}
} // 命名空间 agentluo::ui_shell::builtin
