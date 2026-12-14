/**
 * 依赖通话服务快照、模块内桥接与共享绘制组件，注册通话浮层并分离计时、状态、波形和操作。
 */
#include <agentluo/contracts/ui_shell.hpp>
#include <agentluo/contracts/ui_layout.hpp>
#include <agentluo/contracts/call.hpp>
#include <agentluo/contracts/json.hpp>
#include <string>
#include <utility>
#include "builtin_plugins.hpp"
#include <chrono>
#include <ui_shell/draw_components.hpp>
#include <ui_shell/ui_icons.hpp>

namespace agentluo::ui_shell::builtin {
namespace {
struct CallState {
    Json call_;
    bool active_;
    bool connecting_;

    explicit CallState(const Json& snapshot) : call_(snapshot.value("call", Json::object())) {
        const auto state = call_.value("state", "idle");
        active_ = state != "idle" && state != "ended";
        connecting_ = state == "ringing" || state == "connecting" || state == "dialing";
    }
};

class CallTimer {
  public:
    long long elapsed_seconds(const CallState& state) {
        const auto call_id = state.call_.value("id", "");
        if (state.active_ && (!active_ || call_id_ != call_id)) {
            started_at_ = std::chrono::steady_clock::now();
            call_id_ = call_id;
        }
        active_ = state.active_;
        return active_
                   ? std::chrono::duration_cast<std::chrono::seconds>(std::chrono::steady_clock::now() - started_at_)
                         .count()
                   : 0;
    }

  private:
    std::string call_id_;
    std::chrono::steady_clock::time_point started_at_{};
    bool active_{};
};

void draw_call_status(const UiTheme& theme, const CallState& state, long long elapsed_seconds) {
    const auto position_px = ImGui::GetCursorScreenPos();
    draw_status_dot(ImGui::GetWindowDrawList(),
                    ImVec2(position_px.x + 6.f, position_px.y + 10.f),
                    4.5f,
                    ImGui::GetColorU32(theme.color(state.active_ ? "ok" : "muted")),
                    state.active_);
    ImGui::SetCursorPosX(ImGui::GetCursorPosX() + 18.f);
    ImGui::Text("%s    %02lld:%02lld",
                state.active_ ? (state.connecting_ ? "呼叫中" : "通话中") : "等待接通",
                elapsed_seconds / 60,
                elapsed_seconds % 60);
    const auto reason = state.call_.value("reason", std::string{});
    if (!reason.empty()) {
        ImGui::TextWrapped("%s", reason.c_str());
    }
}

void draw_call_waveform(const UiTheme& theme, const Json& snapshot, const CallState& state, float width_px) {
    const auto origin_px = ImGui::GetCursorScreenPos();
    const float step_px = theme.metric("item_spacing_x");
    const float bar_width_px = theme.metric("border_width") * 3;
    const float height_px = theme.metric("touch_height");
    const float level = detail::playback_level(snapshot);
    const bool speaking = state.active_ && !state.call_.value("muted", false) && level > detail::kAudioLevelThreshold;
    const detail::LevelWaveform waveform{ImVec2(origin_px.x + width_px * 0.5f, origin_px.y),
                                         detail::kCallBarCount,
                                         step_px,
                                         bar_width_px,
                                         height_px,
                                         bar_width_px,
                                         detail::kCallIdleAmplitude,
                                         10,
                                         false};
    detail::draw_level_waveform(theme, waveform, level, speaking);
    ImGui::Dummy(ImVec2(0, height_px));
}

void draw_call_buttons(const UiTheme& theme, const CallState& state, const Bridge& bridge, float width_px) {
    const float step_px = theme.metric("item_spacing_x");
    const ImVec2 size_px(std::max(1.f, (width_px - 2 * step_px) / 3), theme.metric("touch_height") * 1.3f);
    if (!state.active_) {
        detail::ButtonColors colors(theme, "accent", "accent_ink");
        if (ImGui::Button("开始通话", size_px)) {
            bridge->submit("call.start", {});
        }
        return;
    }
    const bool muted = state.call_.value("muted", false);
    if (ImGui::Button(muted ? "取消静音" : "静音", size_px)) {
        bridge->submit("call.mute", {{"value", !muted}});
    }
    ImGui::SameLine(0.f, theme.metric("touch_gap"));
    if (ImGui::Button("一键打断", size_px)) {
        bridge->submit("call.barge_in", {});
    }
    ImGui::SameLine(0.f, theme.metric("touch_gap"));
    detail::ButtonColors colors(theme, "err", "badge_ink");
    if (ImGui::Button("挂断", size_px)) {
        bridge->submit("call.hangup", {});
    }
}
} // 匿名命名空间

void register_call(IUiShellService& shell, Bridge bridge) {
    auto plugin = descriptor(bridge, "builtin.call", "通话", UiSlot::DockOverlay, 30, {ICallService::kServiceId});
    plugin.icon = "call";
    plugin.hero = true;
    plugin.on_activate = [bridge] {
        const CallState state(bridge->snapshot());
        if (!state.active_) {
            bridge->submit("call.start", {});
        }
    };
    auto timer = std::make_shared<CallTimer>();
    plugin.custom_draw = [bridge, timer](const Json& tokens, float width_px, float height_px) {
        const UiTheme theme{bridge->theme(), tokens};
        const auto snapshot = bridge->snapshot();
        const CallState state(snapshot);
        draw_call_status(theme, state, timer->elapsed_seconds(state));
        ImGui::Dummy(ImVec2(0, std::max(0.f, height_px * 0.58f)));
        draw_call_waveform(theme, snapshot, state, width_px);
        draw_call_buttons(theme, state, bridge, width_px);
    };
    shell.register_plugin(std::move(plugin));
}
} // 命名空间 agentluo::ui_shell::builtin
