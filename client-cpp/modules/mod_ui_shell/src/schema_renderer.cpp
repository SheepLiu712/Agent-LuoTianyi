#include <algorithm>
#include <cmath>
#include <cstring>
#include <functional>
#include <tuple>
#include <ui_shell/imgui_scope.hpp>
#include <ui_shell/memory_budget.hpp>
#include <ui_shell/schema_renderer.hpp>

namespace agentluo::ui_shell {
using namespace detail;
void UiSchemaRenderer::render(const std::string& scope,
                              const Json& schema,
                              const UiTheme& theme,
                              const UiActionHandler& action) {
    if (std::this_thread::get_id() != owner_)
        throw std::logic_error("schema rendering requires owner thread");
    const double now = ImGui::GetTime();
    for (auto& [id, entries] : inputs_) {
        (void)id;
        // 暂时折叠或切换页面保留两分钟草稿，长期消失的字段随后释放。
        std::erase_if(entries, [&](const auto& entry) {
            return now - entry.second.last_seen_ > 120.0;
        });
    }
    std::erase_if(inputs_, [](const auto& entry) {
        return entry.second.empty();
    });
    std::string error;
    if (!validate(schema, &error)) {
        ColorScope color(ImGuiCol_Text, theme.color("err"));
        ImGui::TextWrapped("%s", error.c_str());
        return;
    }
    std::vector<Pending> pending;
    budget_limited_ = false;
    {
        IdScope id(scope.c_str());
        if (schema.is_array())
            blocks(scope, "", schema, theme, pending, 0);
        else if (schema.contains("type"))
            block(scope, "root", schema, theme, pending, 0);
        else if (schema.contains("blocks"))
            blocks(scope, "", schema["blocks"], theme, pending, 0);
    }
    if (budget_limited_) {
        ColorScope color(ImGuiCol_Text, theme.color("warn"));
        ImGui::TextWrapped("输入状态预算已满，保留已有草稿；部分新字段或后端更新尚未应用。");
    }
    // 仅在内部窗口、表格、ID 和样式作用域均退出后分发。
    for (const auto& event : pending)
        if (action && !event.action_.empty())
            action(event.action_, event.payload_);
}
} // namespace agentluo::ui_shell
