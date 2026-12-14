/**
 * 依赖认证服务快照、配对状态与 ImGui 作用域，分别绘制手机配对、协议确认和认证表单。
 */
#include "builtin_plugins.hpp"
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/json.hpp>
#include <agentluo/contracts/ui_layout.hpp>
#include <agentluo/contracts/ui_shell.hpp>
#include <array>
#include <string>
#include <ui_shell/draw_components.hpp>
#include <ui_shell/imgui_scope.hpp>
#include <utility>

namespace agentluo::ui_shell::builtin {
namespace {
struct AuthForm {
    std::array<char, 512> server_{};
    std::array<char, 128> user_{}, password_{}, invite_{};
};
void draw_agreement(const Bridge& bridge, const UiTheme& theme, const Json& snapshot) {
    const float touch = theme.metric("touch_height");

    const auto agreement = snapshot.value("agreement", Json::object());
    ImGui::TextWrapped("403 · 协议确认 · %s", agreement.value("version", "").c_str());
    {
        const bool open =
            ImGui::BeginChild("agreement",
                              ImVec2(0, ImGui::GetContentRegionAvail().y * theme.metric("agreement_height_ratio")),
                              ImGuiChildFlags_Borders);
        detail::EndScope scope{detail::EndScope::Child};
        if (open)
            ImGui::TextWrapped("%s", agreement.value("content", "").c_str());
    }
    if (ImGui::Button("同意并重试", ImVec2(0, touch)))
        bridge->submit("auth.accept", {});
    ImGui::TextWrapped("同意后继续原登录或注册请求。协议更新时会重新展示。可关闭弹窗稍后处理。");
}
void draw_credentials(const Bridge& bridge,
                      const UiTheme& theme,
                      const Json& snapshot,
                      const std::shared_ptr<AuthForm>& form_state) {
    const float touch = theme.metric("touch_height");
    const float width = ImGui::GetContentRegionAvail().x;
    const auto& style = ImGui::GetStyle();
    const float gap = style.ItemSpacing.x;
    const float field_min = ImGui::CalcTextSize("服务器地址").x + 2 * style.FramePadding.x;
    const bool two_columns = width >= 2 * field_min + gap;
    const float field_width = two_columns ? (width - gap) * 0.5f : width;
    const auto input = [field_width](const char* label, const char* id, auto& buffer, ImGuiInputTextFlags flags = 0) {
        ImGui::BeginGroup();
        ImGui::TextUnformatted(label);
        ImGui::SetNextItemWidth(field_width);
        ImGui::InputText(id, buffer.data(), buffer.size(), flags);
        ImGui::EndGroup();
    };
    input("服务器地址", "##server", form_state->server_);
    if (two_columns)
        ImGui::SameLine();
    input("用户名", "##username", form_state->user_);
    input("密码", "##password", form_state->password_, ImGuiInputTextFlags_Password);
    if (two_columns)
        ImGui::SameLine();
    input("邀请码", "##invite", form_state->invite_);
    const Json payload{{"server_url", form_state->server_.data()},
                       {"username", form_state->user_.data()},
                       {"password", form_state->password_.data()},
                       {"invite_code", form_state->invite_.data()}};
    constexpr std::array actions{std::pair{"登录", "auth.login"},
                                 std::pair{"自动登录", "auth.auto_login"},
                                 std::pair{"注册", "auth.register"},
                                 std::pair{"重置密码", "auth.reset"}};
    float button_min = touch;
    for (const auto& item : actions)
        button_min = std::max(button_min, ImGui::CalcTextSize(item.first).x + 2 * style.FramePadding.x);
    std::size_t columns = actions.size();
    while (columns > 1 && columns * (button_min + gap) > width + gap)
        columns /= 2;
    const float button_width = (width + gap) / columns - gap;
    for (std::size_t i = 0; i < actions.size(); ++i) {
        if (i % columns != 0)
            ImGui::SameLine();
        const auto& [label, action] = actions[i];
        if (ImGui::Button(label, ImVec2(button_width, touch))) {
            bridge->submit(action, payload);
            form_state->password_.fill(0);
        }
    }
    ImGui::TextWrapped("注册/重置使用当前 auth 地址；地址变更先登录。Client LLM 密钥仅驻留内存。");
    if (const auto error = snapshot.value("last_error", ""); !error.empty())
        ImGui::TextWrapped("%s", error.c_str());
}
} // 匿名命名空间
void register_auth(IUiShellService& shell, Bridge bridge) {
    auto form_state = std::make_shared<AuthForm>();
    const auto server = bridge->snapshot().value("server_url", std::string{});
    std::copy_n(server.data(), std::min(server.size(), form_state->server_.size() - 1), form_state->server_.data());
    auto plugin = descriptor(bridge, "builtin.auth", "账号与协议", UiSlot::Modal, 10, {IAuthService::kServiceId});
    plugin.default_visible = false;
    plugin.custom_draw = [bridge, form_state](const Json& tokens, float, float) {
        const UiTheme theme{bridge->theme(), tokens};
        const auto snapshot = bridge->snapshot();
        if (snapshot.value("agreement_required", false)) {
            draw_agreement(bridge, theme, snapshot);
        } else {
            if (!logged_in(snapshot))
                detail::draw_pairing_card(theme, snapshot.value("pairing", Json::object()), false);
            draw_credentials(bridge, theme, snapshot, form_state);
        }
    };
    shell.register_plugin(std::move(plugin));
}
} // 命名空间 agentluo::ui_shell::builtin
