/**
 * 依赖业务服务标识与模块内声明式组件，按服务生成外观、缓存、传输和内存密钥设置。
 */
#include <agentluo/contracts/ui_shell.hpp>
#include <agentluo/contracts/ui_layout.hpp>
#include <agentluo/contracts/live2d.hpp>
#include <agentluo/contracts/client_llm.hpp>
#include <agentluo/contracts/data_transfer.hpp>
#include <agentluo/contracts/display.hpp>
#include <agentluo/contracts/local_ux.hpp>
#include <agentluo/contracts/sync.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstdint>
#include <utility>
#include "builtin_plugins.hpp"

namespace agentluo::ui_shell::builtin {
namespace {
Json appearance_blocks(const Json& layout) {
    Json blocks = Json::array({card(
        "appearance",
        "外观",
        Json::array({Json{{"type", "grid"},
                          {"id", "theme_row"},
                          {"columns", 2},
                          {"items",
                           Json::array({button("日间 · 天依蓝", "ui.set_theme", {{"theme", "light_tianyi"}}),
                                        button("夜间 · 月夜紫", "ui.set_theme", {{"theme", "dark_moonlight"}})})}},
                     toggle("auto_theme",
                            "光感自动切换",
                            layout.value("auto_theme_from_light_sensor", true),
                            "settings.auto_theme"),
                     form("threshold",
                          "设置光照阈值",
                          "settings.light_threshold",
                          Json::array({field(
                              "lux",
                              "夜间阈值 lux",
                              std::to_string(layout.value("light_sensor_dark_threshold_lux", 80.0)))}))}))});

    return blocks;
}
void append_cache_controls(Json& blocks, const Json& snapshot) {
    const auto cache = snapshot.value("cache", Json::object());
    blocks.push_back(card(
        "cache",
        "本地缓存",
        Json::array(
            {text("assistant_tts 永久免淘汰（包含配额清理）"),
             text("缓存 " + std::to_string(cache.value("total_bytes", std::uint64_t{}) / 1024 / 1024) + " MiB"),
             form("quota",
                  "设置缓存配额",
                  "cache.quota",
                  Json::array({field("mib", "配额 MiB", std::to_string(cache.value("quota_mib", std::uint64_t{})))})),
             button("清理图片", "cache.prune", {{"scope", "image"}}),
             button("清理用户语音", "cache.prune", {{"scope", "user_audio"}}),
             button("清理可淘汰缓存", "cache.prune", {{"scope", "all"}}),
             button("刷新用量", "cache.stats")})));
}
void append_transfer_controls(Json& blocks, const Json& snapshot) {
    const auto preview = snapshot.value("import_preview", Json::object());
    blocks.push_back(
        card("transfer",
             "数据导入与导出",
             Json::array(
                 {form("export",
                       "导出",
                       "data.export",
                       Json::array(
                           {field("scope", "范围", "all"), field("format", "格式", "zip"), field("path", "输出路径")})),
                  form("import",
                       "预览导入（最多 1 MiB）",
                       "data.preview",
                       Json::array({field("path", "文件路径"),
                                    field("format", "来源格式", "auto"),
                                    field("scope", "范围", "all"),
                                    field("character_id", "角色", "luotianyi")})),
                  text(preview.dump(2)),
                  form("commit",
                       "合并导入",
                       "data.commit",
                       Json::array({field("preview_id", "预览 ID", preview.value("preview_id", ""))}))})));
}
} // 匿名命名空间
void register_settings(IUiShellService& shell, Bridge bridge) {
    auto plugin = descriptor(bridge, "builtin.settings", "设置", UiSlot::DockDrawer, 80);
    plugin.icon = "settings";
    plugin.on_activate = [bridge] {
        if (bridge->has_service(ISyncService::kServiceId) || bridge->has_service(ILocalUxService::kServiceId))
            bridge->submit("cache.stats", {});
    };
    plugin.schema_provider = [bridge] {
        const auto snapshot = bridge->snapshot(), layout = bridge->layout();
        Json blocks = appearance_blocks(layout);
        if (bridge->has_service(IDisplayHost::kServiceId) || bridge->has_service(ILive2DService::kServiceId))
            blocks.push_back(
                toggle("transparent", "窗口透明", snapshot.value("transparent", true), "display.transparent"));
        if (bridge->has_service(ISyncService::kServiceId) || bridge->has_service(ILocalUxService::kServiceId)) {
            append_cache_controls(blocks, snapshot);
        }
        if (bridge->has_service(IDataTransferService::kServiceId)) {
            append_transfer_controls(blocks, snapshot);
        }
        if (bridge->has_service(IClientLlmService::kServiceId))
            blocks.push_back(card("llm",
                                  "Client LLM · 密钥仅驻留内存",
                                  Json::array({form("provider",
                                                    "应用内存密钥",
                                                    "client_llm.configure",
                                                    Json::array({field("type_id", "类型 ID"),
                                                                 field("base_url", "API 地址"),
                                                                 field("model", "模型"),
                                                                 field("api_key", "API 密钥", "", true)}))})));
        blocks.push_back(text(snapshot.value("last_error", "")));
        return Json{{"blocks", blocks}};
    };
    shell.register_plugin(std::move(plugin));
}
} // 命名空间 agentluo::ui_shell::builtin
