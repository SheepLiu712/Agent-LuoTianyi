#pragma once
#include <agentluo/contracts/ui_layout.hpp>
#include <agentluo/contracts/ui_plugin.hpp>
#include <agentluo/contracts/ui_shell.hpp>
namespace {
using namespace agentluo;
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
Json slider(const char* id, const char* label, double value, double minimum, double maximum) {
    return {{"type", "slider"},
            {"id", id},
            {"label", label},
            {"value", value},
            {"min", minimum},
            {"max", maximum},
            {"action", "settings.layout_field"},
            {"payload", {{"key", id}}}};
}
Json layout_controls(const Json& snapshot, const Json& config) {
    Json layout = Json::array();
    Json dock_buttons = Json::array();
    for (const auto& [edge, label] :
         {std::pair{"left", "左侧栏"}, {"bottom", "底部栏"}, {"right", "右侧栏"}, {"top", "顶部栏"}})
        dock_buttons.push_back(button(label, "ui.set_layout", {{"layout", {{"dock_position", edge}}}}));
    layout.push_back({{"type", "section"}, {"text", "导航栏位置"}});
    layout.push_back({{"type", "grid"}, {"id", "dock_pos"}, {"columns", 4}, {"items", dock_buttons}});
    Json side_buttons = Json::array();
    for (const auto& [side, label] : {std::pair{"right", "右侧抽屉"}, {"left", "左侧抽屉"}})
        side_buttons.push_back(button(label, "ui.set_layout", {{"layout", {{"drawer_side", side}}}}));
    layout.push_back({{"type", "section"}, {"text", "抽屉弹出方向"}});
    layout.push_back({{"type", "grid"}, {"id", "drawer_side"}, {"columns", 2}, {"items", side_buttons}});
    layout.push_back(slider("drawer_width_ratio", "抽屉宽占比", config.value("drawer_width_ratio", .48), .32, .56));
    layout.push_back(slider("stage_scale", "角色缩放", config.value("stage_scale", 1.0), .75, 1.25));
    layout.push_back(slider("stage_offset_x", "角色水平偏移", config.value("stage_offset_x", 0.0), -160, 160));
    layout.push_back(toggle("dodge",
                            "抽屉自动避让",
                            config.value("drawer_dodge_stage", true),
                            "settings.layout_field",
                            {{"key", "drawer_dodge_stage"}}));
    Json preset_buttons = Json::array();
    for (const auto& [preset, label] :
         {std::pair{"rail_left", "左侧栏预设"}, {"bottom_dock", "底部栏预设"}, {"zen", "禅意模式"}})
        preset_buttons.push_back(button(label, "ui.apply_preset", {{"preset", preset}}));
    layout.push_back({{"type", "section"}, {"text", "布局预设"}});
    layout.push_back({{"type", "grid"}, {"id", "presets"}, {"columns", 3}, {"items", preset_buttons}});
    layout.push_back(
        {{"type", "grid"},
         {"id", "layout_io"},
         {"columns", 2},
         {"items",
          Json::array({button("导出布局预览", "ui.export_layout"), button("保存布局配置", "ui.save_layout")})}});
    if (snapshot.contains("layout_export"))
        layout.push_back(text(snapshot["layout_export"].dump(2)));
    return layout;
}
Json plugin_controls(IUiShellService& shell) {
    Json plugins = Json::array();
    for (const auto& plugin : shell.list_plugins()) {
        const auto id = plugin.at("plugin_id").get<std::string>();
        const int order = plugin.value("order", 100);
        Json controls = Json::array({text(plugin.value("source", "") + " · " + plugin.value("slot", "") + " · " +
                                          (plugin.value("backend_ready", false) ? "后端运行中" : "后端未加载"))});
        if (plugin.value("allow_hide", true))
            controls.push_back(
                toggle(id, "UI 可见", plugin.value("ui_visible", true), "ui.set_visible", {{"plugin_id", id}}));
        controls.push_back(
            button("上移", "ui.set_order", {{"plugin_id", id}, {"order", order > -2147483638 ? order - 10 : order}}));
        controls.push_back(
            button("下移", "ui.set_order", {{"plugin_id", id}, {"order", order < 2147483637 ? order + 10 : order}}));
        if (plugin["slot"] == "hud_left" || plugin["slot"] == "hud_right")
            controls.push_back(button("交换左右 HUD",
                                      "ui.set_slot",
                                      {{"plugin_id", id}, {"slot", plugin["slot"] == "hud_left" ? "hud_right" : "hud_left"}}));
        plugins.push_back(card(id, plugin.value("title", id), controls));
    }
    return plugins;
}
Json backend_controls(const Json& snapshot) {
    Json backend = Json::array();
    backend.push_back(button("切换存储后端 (SQLite / Memory)", "module.swap_sync"));
    for (const auto& module : snapshot.value("modules", Json::array())) {
        const auto id = module.value("id", "");
        Json actions = Json::array({text(module.value("state", ""))});
        if (!module.value("render_host", false) && id != "ui_shell" && id != "debug_panel" && id != "kernel" &&
            id != "host") {
            actions.push_back(button("卸载", "module.unload", {{"id", id}}));
            actions.push_back(button("重载", "module.reload", {{"id", id}}));
        }
        backend.push_back(card(id, id, actions));
    }
    for (const auto& id : snapshot.value("reloadable_modules", Json::array()))
        backend.push_back(button("加载 " + id.get<std::string>(), "module.load", {{"id", id}}));
    backend.push_back(form(
        "module", "加载模块", "module.load", Json::array({field("id", "模块 ID"), field("path", "模块路径（可选）")})));
    backend.push_back(button("卸载 GUI", "gui.unload"));
    return backend;
}

inline Json panel_schema(
    IUiShellService& shell, bool maintenance, const Json& modules, const Json& exported, const std::string& error) {
    if (!maintenance)
        return Json{{"blocks",
                     Json::array({card(
                         "maint",
                         "维护与诊断",
                         Json::array({text("Module and layout controls require session unlock."),
                                      toggle("maint_on", "解锁维护模式", false, "ui.maint", {{"value", true}})}))})}};
    Json snapshot{{"modules", modules}, {"reloadable_modules", Json::array()}};
    if (!exported.is_null())
        snapshot["layout_export"] = exported;
    return Json{
        {"blocks",
         Json::array(
             {toggle("maint_off", "锁定维护模式", true, "ui.maint", {{"value", false}}),
              card("layout", "全局布局自定义", layout_controls(snapshot, shell.export_layout_config().at("layout"))),
              card("plugins", "UI 插件显隐、排序与槽位", plugin_controls(shell)),
              card("backend", "后端模块", backend_controls(snapshot)),
              text(error)})}};
}
}
