/**
 * 依赖聊天与回放服务快照及共享绘制组件，分区绘制会话栏、消息、快捷词和输入卡片。
 */
#include "builtin_plugins.hpp"
#include <agentluo/contracts/audio_replay.hpp>
#include <agentluo/contracts/chat.hpp>
#include <agentluo/contracts/json.hpp>
#include <agentluo/contracts/local_ux.hpp>
#include <agentluo/contracts/sync.hpp>
#include <agentluo/contracts/ui_layout.hpp>
#include <agentluo/contracts/ui_shell.hpp>
#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <string>
#include <ui_shell/draw_components.hpp>
#include <ui_shell/imgui_scope.hpp>
#include <ui_shell/ui_icons.hpp>
#include <utility>

namespace agentluo::ui_shell::builtin {
namespace {
struct ChatComposer {
    std::array<char, 8192> text_{};
};
struct ChatScrollState {
    std::size_t count_{};
    bool stick_{true};
};
struct ComposerMetrics {
    Json prompts;
    float composer_height_px;
    float list_height_px;
};
void draw_session_actions(const Bridge& bridge, const UiTheme& theme, const Json& snapshot) {
    const bool online = snapshot.value("chat_ready", false);
    const float touch = theme.metric("touch_height");
    const float touch_gap = theme.metric("touch_gap");
    auto* draw = ImGui::GetWindowDrawList();
    // 状态与会话快捷操作栏
    {
        const auto pos = ImGui::GetCursorScreenPos();
        draw_status_dot(draw,
                        ImVec2(pos.x + theme.metric("chat_status_dot_size") * 0.5f, pos.y + touch * 0.5f),
                        theme.metric("chat_status_dot_size") * 0.5f,
                        ImGui::GetColorU32(theme.color(online ? "ok" : "muted")),
                        online);
        ImGui::SetCursorPosX(ImGui::GetCursorPosX() + theme.metric("chat_status_label_x"));
        ImGui::AlignTextToFramePadding();
        ImGui::TextColored(theme.color(online ? "ok" : "muted"), "%s", online ? "在线" : "离线");
        ImGui::SameLine();
        ImGui::TextColored(theme.color("muted"), "· %s", snapshot.value("sync_provider", std::string("本地")).c_str());

        const float actions_w = bridge->has_service(ISyncService::kServiceId) ? 2 * touch + touch_gap : touch;
        const float avail_x = ImGui::GetContentRegionAvail().x;
        if (avail_x > actions_w) {
            ImGui::SameLine();
            ImGui::SetCursorPosX(ImGui::GetCursorPosX() + avail_x - actions_w);
        } else {
            ImGui::SameLine();
        }
        if (ImGui::Button("连接", ImVec2(touch, touch)))
            bridge->submit("chat.connect", {});
        if (bridge->has_service(ISyncService::kServiceId)) {
            ImGui::SameLine(0.f, touch_gap);
            if (ImGui::Button(online ? "历史" : "本地", ImVec2(touch, touch)))
                bridge->submit("chat.history", {{"local_only", !online}});
        }
    }

    const Json empty_history = Json::object(), empty_items = Json::array();
    const auto& history = snapshot.contains("history") ? snapshot.at("history") : empty_history;
    const auto& history_items = history.contains("items") ? history.at("items") : empty_items;
    if (history.value("has_more", false) && !history_items.empty() && ImGui::Button("加载更早消息", ImVec2(-1, touch)))
        bridge->submit(
            "chat.history",
            {{"through_index", std::max<std::int64_t>(0, history_items.front().value("index", std::int64_t{1}) - 1)},
             {"local_only", history.value("offline", false)}});
}

ComposerMetrics measure_composer(const UiTheme& theme, const Json& snapshot, float width) {
    const float touch = theme.metric("touch_height");
    const float touch_gap = theme.metric("touch_gap");
    const auto prompts = snapshot.value("quick_prompts", Json::array({"今天过得怎么样？", "陪我聊聊吧"}));
    // 输入区预留高度随实际提示行数变化，不再固定为 154px。
    ImGui::PushFont(nullptr, theme.metric("font_size_body"));
    const float chip_min_width_px = touch;
    float chips_width_px = 0.f;
    int chip_rows = 1;
    const float chip_available_width_px = std::max(1.f, width);
    for (const auto& prompt : prompts) {
        if (!prompt.is_string())
            continue;
        const float chip_width_px =
            std::max(chip_min_width_px,
                     ImGui::CalcTextSize(prompt.get<std::string>().c_str()).x + 2 * theme.metric("prompt_padding_x"));
        if (chips_width_px > 0.f && chips_width_px + touch_gap + chip_width_px > chip_available_width_px) {
            ++chip_rows;
            chips_width_px = chip_width_px;
        } else
            chips_width_px += (chips_width_px > 0.f ? touch_gap : 0.f) + chip_width_px;
    }
    ImGui::PopFont();
    // 确定高度：快捷词行加上固定高度的输入卡片
    // （内边距 + 输入行 + 操作行）。自动调整输入区大小曾导致
    // 消息列表预留高度不足，裁切发送按钮。
    const float spacing_y = theme.metric("item_spacing_y");
    const float chips_height_px = chip_rows * touch + static_cast<float>(std::max(0, chip_rows - 1)) * spacing_y;
    const float composer_height_px = 2 * theme.metric("composer_padding_y") + touch + spacing_y + touch;
    const float composer_reserve = chips_height_px + spacing_y + composer_height_px + spacing_y;
    // 抽屉主体是可滚动子窗口；从 ImGui 获取剩余高度，
    // 可使输入区留在视口内，避免将
    // 发送按钮推到抽屉边缘下方。
    const float list_height_px =
        std::max(theme.metric("message_list_min_height"), ImGui::GetContentRegionAvail().y - composer_reserve);

    return {prompts, composer_height_px, list_height_px};
}

void draw_message_bubble(const UiTheme& theme, const Json& message, bool user, float bubble_width_px) {
    {
        detail::ColorScope background(ImGuiCol_ChildBg, theme.color(user ? "bubble_user" : "bubble_ai"));
        detail::ColorScope border(ImGuiCol_Border, theme.color(user ? "bubble_user" : "bubble_ai_border"));
        detail::ColorScope text_color(ImGuiCol_Text, theme.color(user ? "bubble_user_ink" : "ink"));
        detail::StyleScope rounding(ImGuiStyleVar_ChildRounding, theme.metric("card_rounding"));
        detail::StyleScope padding(ImGuiStyleVar_WindowPadding,
                                   ImVec2(theme.metric("bubble_padding_x"), theme.metric("bubble_padding_y")));
        const bool visible = ImGui::BeginChild("bubble",
                                               ImVec2(bubble_width_px, 0),
                                               ImGuiChildFlags_Borders | ImGuiChildFlags_AutoResizeY,
                                               ImGuiWindowFlags_NoScrollbar | ImGuiWindowFlags_NoScrollWithMouse);
        detail::EndScope child{detail::EndScope::Child};
        if (visible) {
            ImGui::PushFont(nullptr, theme.metric("font_size_aux"));
            ImGui::TextColored(theme.color(user ? "accent_deep" : "muted"), "%s", user ? "我" : "天依");
            ImGui::PopFont();
            ImGui::TextWrapped("%s", message.value("text", "").c_str());
            if (message.value("text_truncated", false))
                ImGui::TextColored(theme.color("muted"), "长消息仅显示预览");
        }
    }
}

void draw_message_replay(const Bridge& bridge,
                         const UiTheme& theme,
                         const Json& snapshot,
                         const std::string& uuid,
                         bool user,
                         float available_width_px,
                         float bubble_width_px) {
    const float touch = theme.metric("touch_height");
    if (user)
        ImGui::SetCursorPosX(ImGui::GetCursorPosX() + available_width_px - bubble_width_px);
    const char* label = user ? "语音消息" : "重放语音";
    const float button_width_px = theme.metric("replay_button_width"), button_height_px = touch;
    if (ImGui::InvisibleButton("##play_tts", ImVec2(button_width_px, button_height_px)))
        bridge->submit(user ? "chat.play_voice" : "chat.play_tts", {{"uuid", uuid}});
    const bool hovered = ImGui::IsItemHovered();
    const auto minimum = ImGui::GetItemRectMin(), maximum = ImGui::GetItemRectMax();
    auto* draw = ImGui::GetWindowDrawList();
    draw->AddRectFilled(minimum,
                        maximum,
                        ImGui::GetColorU32(theme.color(hovered ? "btn_hover" : "btn_bg")),
                        theme.metric("control_rounding"));
    const float center_y_px = (minimum.y + maximum.y) * 0.5f;
    draw_icon(draw,
              "play",
              ImVec2(minimum.x + theme.metric("replay_icon_x"), center_y_px),
              theme.metric("replay_icon_size"),
              ImGui::GetColorU32(theme.color("accent_deep")),
              theme.metric("icon_stroke"));
    ImGui::PushFont(nullptr, theme.metric("font_size_aux"));
    const auto text_size = ImGui::CalcTextSize(label);
    draw->AddText(ImVec2(minimum.x + theme.metric("replay_text_x"), center_y_px - text_size.y * 0.5f),
                  ImGui::GetColorU32(theme.color("ink2")),
                  label);
    ImGui::PopFont();
    ImGui::SameLine(0.f, theme.metric("item_spacing_x"));
    detail::draw_replay_waveform(theme, snapshot, uuid, button_height_px);
}

void draw_message(const Bridge& bridge, const UiTheme& theme, const Json& snapshot, const Json& message) {
    const auto uuid = message.value("uuid", "");
    detail::IdScope id(uuid.c_str());
    const bool user = message.value("role", "") == "user";
    const float available_width_px = ImGui::GetContentRegionAvail().x;
    const float bubble_width_px = std::max(std::min(theme.metric("bubble_min_width"), available_width_px),
                                           available_width_px * theme.metric("bubble_width_ratio"));
    if (user)
        ImGui::SetCursorPosX(ImGui::GetCursorPosX() + available_width_px - bubble_width_px);
    draw_message_bubble(theme, message, user, bubble_width_px);
    if (bridge->has_service(IAudioReplayService::kServiceId) &&
        (!user || message.value("type", "") == "voice" || message.value("type", "") == "audio")) {
        draw_message_replay(bridge, theme, snapshot, uuid, user, available_width_px, bubble_width_px);
    }
    ImGui::Dummy(ImVec2(0, theme.metric("bubble_gap")));
}

void draw_messages(const Bridge& bridge,
                   const UiTheme& theme,
                   const Json& snapshot,
                   const std::shared_ptr<ChatScrollState>& scroll,
                   float list_height_px) {
    const float touch = theme.metric("touch_height");
    const float touch_gap = theme.metric("touch_gap");
    {
        detail::ColorScope list_background(ImGuiCol_ChildBg, ImVec4(0, 0, 0, 0));
        const bool open = ImGui::BeginChild("messages", ImVec2(0, list_height_px));
        detail::EndScope scope{detail::EndScope::Child};
        if (open) {
            const Json empty_messages = Json::array();
            const auto& messages = snapshot.contains("messages") ? snapshot.at("messages") : empty_messages;
            if (messages.empty()) {
                ImGui::Dummy(ImVec2(0, theme.metric("chat_empty_gap")));
                ImGui::TextColored(theme.color("muted"), "和天依打个招呼吧，想说什么都可以。");
            }
            // 仅绘制可见区域内的气泡；否则 200 条历史消息
            // 会在每帧为每条消息调用一次 BeginChild。
            const float scroll_y = ImGui::GetScrollY();
            const float view_height_px = std::max(1.f, ImGui::GetContentRegionAvail().y);
            const float bubble_estimate =
                ImGui::GetTextLineHeight() * 2 + 2 * theme.metric("bubble_padding_y") + touch_gap;
            const float row_estimate = bubble_estimate + touch + touch_gap;
            const std::size_t first =
                std::min(messages.size(),
                         static_cast<std::size_t>(std::max(0.f, std::floor((scroll_y - row_estimate) / row_estimate))));
            const std::size_t last = std::min(
                messages.size(),
                static_cast<std::size_t>(std::ceil((scroll_y + view_height_px + row_estimate) / row_estimate)) + 1);
            if (first > 0)
                ImGui::Dummy(ImVec2(0, static_cast<float>(first) * row_estimate));
            ImGuiListClipper clipper;
            clipper.Begin(static_cast<int>(last - first), row_estimate);
            while (clipper.Step())
                for (int row = clipper.DisplayStart; row < clipper.DisplayEnd; ++row) {
                    draw_message(bridge, theme, snapshot, messages[first + static_cast<std::size_t>(row)]);
                }
            clipper.End();
            if (last < messages.size())
                ImGui::Dummy(ImVec2(0, static_cast<float>(messages.size() - last) * row_estimate));
            // 每帧检查用户的位置；条数达到上限后仍然能识别主动上滚。
            // 窗口上一帧的滚动上限在本帧结束时才更新，适合判断内容变化前是否位于底部。
            scroll->stick_ = scroll->count_ == 0 || ImGui::GetScrollY() >= ImGui::GetScrollMaxY() - 1.f;
            if (ImGui::IsWindowHovered() && ImGui::GetIO().MouseWheel > 0)
                scroll->stick_ = false;
            scroll->count_ = messages.size();
            if (scroll->stick_)
                ImGui::SetScrollHereY(1.f);
        }
    }
}

void draw_prompt_chips(const UiTheme& theme, const Json& prompts, const std::shared_ptr<ChatComposer>& draft) {
    const float touch = theme.metric("touch_height");
    const float touch_gap = theme.metric("touch_gap");
    // 快捷提示词（水平换行）；点击仅填入草稿，绝不发送。
    int prompt_index = 0;
    for (const auto& prompt : prompts) {
        if (!prompt.is_string())
            continue;
        const auto value = prompt.get<std::string>();
        const float chip_width_px =
            std::max(touch, ImGui::CalcTextSize(value.c_str()).x + 2 * theme.metric("prompt_padding_x"));
        if (prompt_index++ > 0 && ImGui::GetContentRegionAvail().x >= chip_width_px + touch_gap)
            ImGui::SameLine(0.f, touch_gap);
        detail::ColorScope chip_background(ImGuiCol_Button, theme.color("btn_bg"));
        detail::ColorScope chip_hover(ImGuiCol_ButtonHovered, theme.color("btn_hover"));
        detail::StyleScope chip_rounding(ImGuiStyleVar_FrameRounding, theme.metric("control_rounding"));
        if (ImGui::Button(value.c_str(), ImVec2(chip_width_px, touch))) {
            draft->text_.fill(0);
            std::copy_n(value.data(), std::min(value.size(), draft->text_.size() - 1), draft->text_.data());
        }
    }
}

void draw_record_button(const Bridge& bridge, const UiTheme& theme, const Json& snapshot, float touch) {
    const float button_height_px = touch;
    const bool recording = snapshot.value("recording", false);
    {
        detail::ColorScope record_background(ImGuiCol_Button, theme.color(recording ? "err" : "btn_bg"));
        detail::ColorScope record_ink(ImGuiCol_Text, theme.color(recording ? "badge_ink" : "ink"));
        if (ImGui::Button(recording ? "停止并发送" : "语音",
                          ImVec2(std::max(theme.metric("chat_media_width"), 0.f), button_height_px)))
            bridge->submit(recording ? "chat.send_recording" : "audio.record", {});
    }
}
void draw_composer(const Bridge& bridge,
                   const UiTheme& theme,
                   const Json& snapshot,
                   const std::shared_ptr<ChatComposer>& draft,
                   const std::shared_ptr<bool>& image_hint,
                   float width,
                   float composer_height_px) {
    const float touch = theme.metric("touch_height");
    const float touch_gap = theme.metric("touch_gap");
    // 统一的扁平输入卡片
    {
        detail::ColorScope background(ImGuiCol_ChildBg, theme.color("subtle"));
        detail::ColorScope border(ImGuiCol_Border, theme.color("border"));
        detail::StyleScope rounding(ImGuiStyleVar_ChildRounding, theme.metric("composer_rounding"));
        detail::StyleScope padding(ImGuiStyleVar_WindowPadding,
                                   ImVec2(theme.metric("composer_padding_x"), theme.metric("composer_padding_y")));
        // 显式指定内部高度：窗口内边距不计入子窗口大小，
        // 因此输入卡片不得请求全部预留高度。
        const bool open = ImGui::BeginChild("composer",
                                            ImVec2(std::max(1.f, width), composer_height_px),
                                            ImGuiChildFlags_Borders,
                                            ImGuiWindowFlags_NoScrollbar | ImGuiWindowFlags_NoScrollWithMouse);
        detail::EndScope scope{detail::EndScope::Child};
        if (open) {
            ImGui::SetNextItemWidth(-1);
            detail::ColorScope field_background(ImGuiCol_FrameBg, ImVec4(0, 0, 0, 0));
            detail::StyleScope field_border(ImGuiStyleVar_FrameBorderSize, 0.f);
            detail::StyleScope field_padding(
                ImGuiStyleVar_FramePadding,
                ImVec2(theme.metric("frame_padding_x"),
                       std::max(theme.metric("frame_padding_y"), (touch - ImGui::GetTextLineHeight()) * 0.5f)));
            const bool enter = ImGui::InputTextWithHint("##text",
                                                        "想说什么，都可以慢慢说…",
                                                        draft->text_.data(),
                                                        draft->text_.size(),
                                                        ImGuiInputTextFlags_EnterReturnsTrue);
            const float button_height_px = touch;
            draw_record_button(bridge, theme, snapshot, touch);
            ImGui::SameLine(0.f, touch_gap);
            if (ImGui::Button("图片", ImVec2(theme.metric("chat_media_width"), button_height_px)))
                *image_hint = true;
            ImGui::SameLine(0.f, touch_gap);
            const float send_width_px = theme.metric("chat_send_width");
            const float remaining_width_px = ImGui::GetContentRegionAvail().x;
            if (remaining_width_px > send_width_px)
                ImGui::SetCursorPosX(ImGui::GetCursorPosX() + remaining_width_px - send_width_px);
            {
                detail::ButtonColors primary_colors(theme, "accent", "accent_ink", "accent_hover");
                if ((ImGui::Button("发送", ImVec2(send_width_px, button_height_px)) || enter) && draft->text_[0]) {
                    bridge->submit("chat.send_text", {{"text", draft->text_.data()}});
                    draft->text_.fill(0);
                }
            }
        }
    }
}

} // 匿名命名空间
void register_chat(IUiShellService& shell, Bridge bridge) {
    auto draft = std::make_shared<ChatComposer>();
    // 滚动状态跨帧保留；shared_ptr 使 custom_draw 捕获保持可复制。
    auto scroll = std::make_shared<ChatScrollState>();
    auto image_hint = std::make_shared<bool>(false);
    auto plugin = descriptor(bridge, "builtin.chat", "聊天", UiSlot::DockDrawer, 10, {IChatService::kServiceId});
    plugin.icon = "chat";
    plugin.on_activate = [bridge] {
        if (bridge->has_service(ISyncService::kServiceId))
            bridge->submit("chat.history", {{"local_only", !bridge->snapshot().value("chat_ready", false)}});
        if (bridge->has_service(ILocalUxService::kServiceId))
            bridge->submit("chat.prompts", {});
    };
    plugin.custom_draw = [bridge, draft, scroll, image_hint](const Json& tokens, float width, float) {
        const UiTheme theme{bridge->theme(), tokens};
        const auto snapshot = bridge->snapshot();
        draw_session_actions(bridge, theme, snapshot);
        const auto metrics = measure_composer(theme, snapshot, width);
        draw_messages(bridge, theme, snapshot, scroll, metrics.list_height_px);
        draw_prompt_chips(theme, metrics.prompts, draft);
        draw_composer(bridge, theme, snapshot, draft, image_hint, width, metrics.composer_height_px);
        // 发送图片需要文件路径，无键盘设备无法
        // 提供该路径。保留按钮，但仅说明应在何处操作。
        if (*image_hint)
            ImGui::TextColored(theme.color("muted"), "图片请在手机网页发送");
        const auto error = snapshot.value("last_error", std::string{});
        if (!error.empty())
            ImGui::TextColored(theme.color("err"), "%s", error.c_str());
    };
    shell.register_plugin(std::move(plugin));
}
} // 命名空间 agentluo::ui_shell::builtin
