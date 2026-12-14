/**
 * 依赖模块内桥接、主题与共享绘制组件，注册时钟、环境、健康、主题、账号及字幕插件。
 */
#include <agentluo/contracts/ui_shell.hpp>
#include <agentluo/contracts/ui_layout.hpp>
#include <agentluo/contracts/device_health.hpp>
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/chat.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstdint>
#include <string>
#include "builtin_plugins.hpp"
#include <chrono>
#include <ctime>
#include <iomanip>
#include <sstream>
#include <ui_shell/draw_components.hpp>
#include <ui_shell/ui_icons.hpp>
#include <utility>

namespace agentluo::ui_shell::builtin {
namespace {
std::pair<std::string, std::string> clock_parts() {
    // C++20 chrono 日历避免使用 localtime 的进程级共享缓冲区。
    const auto now = std::chrono::system_clock::now();
    const auto time = std::chrono::system_clock::to_time_t(now);
    std::tm local{};
#ifdef _WIN32
    localtime_s(&local, &time);
#else
    localtime_r(&time, &local);
#endif
    std::ostringstream time_text, date_text;
    time_text << std::put_time(&local, "%H:%M");
    date_text << std::put_time(&local, "%m/%d");
    return {time_text.str(), date_text.str()};
}
std::string metric_value(const Json& snapshot, const char* kind, const char* key, const char* unit) {
    const auto sensors = snapshot.value("sensors", Json::object());
    if (!sensors.contains(kind) || !sensors[kind].contains(key))
        return {};
    const auto& reading = sensors[kind][key];
    if (reading.is_number()) {
        std::ostringstream formatted_value;
        formatted_value << std::fixed << std::setprecision(reading.is_number_integer() ? 0 : 1) << reading.get<double>()
                        << unit;
        return formatted_value.str();
    }
    return reading.dump() + unit;
}
void draw_clock(const Bridge& bridge, const Json& tokens) {
    const UiTheme theme{bridge->theme(), tokens};
    const auto snapshot = bridge->snapshot();
    const auto [time_text, date_text] = clock_parts();
    const bool speaking = snapshot.value("agent_state", "") == "speaking";
    const bool online = snapshot.value("chat_ready", false);
    const char* status_text = speaking ? "播报中" : online ? "在线" : "离线";
    const ImVec4 dot_color = theme.color(speaking ? "accent" : online ? "ok" : "muted");

    ImGui::PushFont(nullptr, theme.metric("font_size_body") * 1.25f);
    const auto time_size = ImGui::CalcTextSize(time_text.c_str());
    ImGui::PopFont();
    ImGui::PushFont(nullptr, theme.metric("font_size_aux"));
    const auto date_size = ImGui::CalcTextSize(date_text.c_str());
    const auto status_size = ImGui::CalcTextSize(status_text);
    ImGui::PopFont();
    const float right_width_px = std::max(date_size.x, 12.f + status_size.x);
    const float card_width_px = 14.f + time_size.x + 12.f + right_width_px + 14.f;
    const float card_height_px = std::max(theme.metric("touch_height"), 46.f);

    const auto bounds = detail::draw_card_surface(theme, ImVec2(card_width_px, card_height_px));
    const auto minimum = bounds.minimum;
    auto* draw = ImGui::GetWindowDrawList();

    ImGui::PushFont(nullptr, theme.metric("font_size_body") * 1.25f);
    draw->AddText(ImVec2(minimum.x + 14.f, minimum.y + (card_height_px - time_size.y) * 0.5f),
                  ImGui::GetColorU32(theme.color("ink")),
                  time_text.c_str());
    ImGui::PopFont();

    const float right_x_px = minimum.x + 14.f + time_size.x + 12.f;
    ImGui::PushFont(nullptr, theme.metric("font_size_aux"));
    const float block_height_px = date_size.y + 4.f + status_size.y;
    const float top = minimum.y + (card_height_px - block_height_px) * 0.5f;
    draw->AddText(ImVec2(right_x_px, top), ImGui::GetColorU32(theme.color("muted")), date_text.c_str());
    const float second_row_y_px = top + date_size.y + 4.f;
    draw_status_dot(draw,
                    ImVec2(right_x_px + 4.f, second_row_y_px + status_size.y * 0.5f),
                    3.5f,
                    ImGui::GetColorU32(dot_color),
                    online || speaking);
    draw->AddText(ImVec2(right_x_px + 12.f, second_row_y_px), ImGui::GetColorU32(theme.color("ink2")), status_text);
    ImGui::PopFont();
}
void register_clock_hud(IUiShellService& shell, const Bridge& bridge) {
    auto clock = descriptor(bridge, "builtin.hud.clock", "时钟状态", UiSlot::HudLeft, 10);
    clock.icon = "clock";
    clock.hud_text_provider = [] { return clock_parts().first; };
    clock.allow_hide = false;
    clock.custom_draw = [bridge](const Json& tokens, float, float) {
        draw_clock(bridge, tokens);
    };
    shell.register_plugin(std::move(clock));
}
void register_sensors_hud(IUiShellService& shell, const Bridge& bridge) {
    auto sensors = descriptor(bridge, "builtin.hud.sensors", "环境", UiSlot::HudLeft, 20, {"agentluo.local_ipc.v1"});
    sensors.icon = "sensors";
    sensors.hud_text_provider = [bridge] {
        const auto snapshot = bridge->snapshot();
        const auto temperature = metric_value(snapshot, "temperature", "celsius", "°C");
        const auto humidity = metric_value(snapshot, "humidity", "percent", "%");
        if (temperature.empty() && humidity.empty())
            return std::string("环境感知 · 待接入");
        std::string formatted_value = temperature.empty() ? "--°C" : temperature;
        formatted_value += " · ";
        formatted_value += humidity.empty() ? "--%" : humidity;
        const auto sensor_snapshot = snapshot.value("sensors", Json::object());
        if (sensor_snapshot.contains("presence") && sensor_snapshot["presence"].contains("present") &&
            sensor_snapshot["presence"]["present"].is_boolean()) {
            formatted_value += sensor_snapshot["presence"]["present"].get<bool>() ? " · 有人" : " · 无人";
        }
        return formatted_value;
    };
    sensors.on_activate = [bridge] {
        bridge->submit("ui.open_drawer", {{"plugin_id", "builtin.sensors"}});
    };
    shell.register_plugin(std::move(sensors));
}
void register_health_hud(IUiShellService& shell, const Bridge& bridge) {
    auto health =
        descriptor(bridge, "builtin.hud.health", "设备健康", UiSlot::HudRight, 10, {IDeviceHealthService::kServiceId});
    health.icon = "health";
    // SoC 温度和可用 RAM 属于维护数据，不放在状态栏中。
    // 插件保持注册，以维持后端就绪检测和维护页面
    // 的功能，但在维护页手动开启前保持隐藏。
    health.default_visible = false;
    health.hud_text_provider = [bridge] {
        const auto health_snapshot = bridge->snapshot().value("health", Json::object());
        const auto ram_mib = health_snapshot.value("mem_available_kib", std::uint64_t{}) / 1024;
        if (health_snapshot.value("has_temp", false)) {
            return std::to_string(static_cast<int>(health_snapshot.value("soc_temp_celsius", 0.0))) + "°C · RAM " +
                   std::to_string(ram_mib) + " MiB";
        }
        return "RAM " + std::to_string(ram_mib) + " MiB";
    };
    health.on_activate = [] {
    };
    shell.register_plugin(std::move(health));
}
void register_theme_hud(IUiShellService& shell, const Bridge& bridge) {
    auto theme = descriptor(bridge, "builtin.hud.theme", "日夜主题", UiSlot::HudRight, 20);
    theme.icon = "sun";
    theme.hud_text_provider = [] {
        return std::string{};
    }; // 纯矢量太阳/月亮图标胶囊
    theme.on_activate = [bridge] {
        bridge->submit("ui.set_theme",
                       {{"theme", bridge->theme() == "dark_moonlight" ? "light_tianyi" : "dark_moonlight"}});
    };
    shell.register_plugin(std::move(theme));
}
void register_auth_hud(IUiShellService& shell, const Bridge& bridge) {
    auto auth = descriptor(bridge, "builtin.hud.auth", "账号", UiSlot::HudRight, 30, {IAuthService::kServiceId});
    auth.icon = "user";
    auth.hud_text_provider = [bridge] {
        const auto snapshot = bridge->snapshot();
        return logged_in(snapshot) ? snapshot.value("user_id", std::string("已登录")) : std::string{};
    };
    auth.on_activate = [bridge] {
        bridge->submit("ui.set_visible", {{"plugin_id", "builtin.auth"}, {"visible", true}});
    };
    shell.register_plugin(std::move(auth));
}
void register_subtitle_hud(IUiShellService& shell, const Bridge& bridge) {
    auto subtitle =
        descriptor(bridge, "builtin.stage.subtitle", "天依字幕", UiSlot::StageWidget, 10, {IChatService::kServiceId});
    subtitle.icon = "chat";
    subtitle.schema_provider = [bridge] {
        const auto snapshot = bridge->snapshot();
        const auto messages = snapshot.value("messages", Json::array());
        for (auto iterator = messages.rbegin(); iterator != messages.rend(); ++iterator)
            if (iterator->value("role", "") == "assistant") {
                const auto replay = snapshot.value("replay", Json::object());
                const bool same = replay.value("message_uuid", "") == iterator->value("uuid", "");
                const bool playing = same && replay.value("state", "idle") == "playing";
                const bool paused = same && replay.value("state", "idle") == "paused";
                return Json{{"blocks",
                             Json::array({text(iterator->value("text", "")),
                                          button(playing ? "暂停播报" : "播放回复",
                                                 playing  ? "replay.pause"
                                                 : paused ? "replay.resume"
                                                          : "chat.play_tts",
                                                 {{"uuid", iterator->value("uuid", "")}})})}};
            }
        return Json{{"blocks", Json::array({text("天依在这里陪着你")})}};
    };
    shell.register_plugin(std::move(subtitle));
}
} // 匿名命名空间
void register_hud(IUiShellService& shell, Bridge bridge) {
    register_clock_hud(shell, bridge);
    register_sensors_hud(shell, bridge);
    register_health_hud(shell, bridge);
    register_theme_hud(shell, bridge);
    register_auth_hud(shell, bridge);
    register_subtitle_hud(shell, bridge);
}
} // 命名空间 agentluo::ui_shell::builtin
