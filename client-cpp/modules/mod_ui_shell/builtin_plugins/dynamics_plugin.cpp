/**
 * 依赖动态服务标识与模块内声明式组件，构造动态列表、回复表单、分页及未读标记。
 */
#include <agentluo/contracts/ui_shell.hpp>
#include <agentluo/contracts/ui_layout.hpp>
#include <agentluo/contracts/dynamics.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstdint>
#include <string>
#include <utility>
#include "builtin_plugins.hpp"

namespace agentluo::ui_shell::builtin {
void register_dynamics(IUiShellService& shell, Bridge bridge) {
    auto plugin =
        descriptor(bridge, "builtin.dynamics", "动态", UiSlot::DockDrawer, 20, {IDynamicsService::kServiceId});
    plugin.icon = "dynamics";
    plugin.badge_provider = [bridge] {
        const auto unread_count = bridge->snapshot().value("unread_count", std::int64_t{});
        return unread_count ? std::to_string(unread_count) : "";
    };
    plugin.on_activate = [bridge] {
        bridge->submit("dynamics.list", {});
        bridge->submit("dynamics.unread", {});
    };
    plugin.schema_provider = [bridge] {
        const auto snapshot = bridge->snapshot();
        const auto page = snapshot.value("dynamics", Json::object());
        Json blocks = Json::array({Json{{"type", "composer"},
                                        {"id", "post"},
                                        {"label", "分享此刻"},
                                        {"placeholder", "想和天依分享什么？"},
                                        {"button", "发动态"},
                                        {"action", "dynamics.post"}},
                                   button("刷新动态", "dynamics.list"),
                                   button("全部已读", "dynamics.read")});
        for (const auto& post : page.value("items", Json::array())) {
            const auto id = post.value("id", "");
            blocks.push_back(card(
                id,
                post.value("author", Json("动态")).is_string() ? post.value("author", std::string("动态")) : "动态",
                Json::array({text(post.value("content", "")),
                             button("查看评论", "dynamics.comments", {{"id", id}}),
                             form("reply",
                                  "回复",
                                  "dynamics.reply",
                                  Json::array({field("content", "评论"), field("parent_id", "回复评论 ID（可选）")}),
                                  {{"id", id}})})));
        }
        if (page.value("has_more", false))
            blocks.push_back(button("下一页", "dynamics.list", {{"cursor", page.value("next_cursor", "")}}));
        const auto comments = snapshot.value("comments", Json::object());
        for (const auto& comment : comments.value("items", Json::array()))
            blocks.push_back(card(comment.value("id", ""), "评论", Json::array({text(comment.value("content", ""))})));
        if (comments.value("has_more", false))
            blocks.push_back(
                button("更多评论",
                       "dynamics.comments",
                       {{"id", snapshot.value("comments_id", "")}, {"cursor", comments.value("next_cursor", "")}}));
        return Json{{"blocks", blocks}};
    };
    plugin.on_action = [bridge](const std::string& action, Json payload) {
        if (action == "dynamics.post")
            payload["content"] = payload.value("text", "");
        bridge->submit(action, payload);
    };
    shell.register_plugin(std::move(plugin));
}
} // 命名空间 agentluo::ui_shell::builtin
