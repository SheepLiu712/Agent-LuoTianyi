/**
 * 依赖传感器与会话快照、主题及共享组件，绘制待机轮播和真实音量驱动的语音舞台。
 */
#include "builtin_plugins.hpp"
#include <agentluo/contracts/json.hpp>
#include <agentluo/contracts/ui_layout.hpp>
#include <agentluo/contracts/ui_shell.hpp>
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <string>
#include <ui_shell/draw_components.hpp>
#include <ui_shell/imgui_scope.hpp>
#include <ui_shell/ui_icons.hpp>
#include <utility>
#include <vector>

namespace agentluo::ui_shell::builtin {
namespace {
// 每张卡片都绑定真实的快照字段；没有数据的卡片完全不提供，
// 确保轮播不会把占位内容伪装成读数。
struct Card {
    std::string id_, title_, body_, subtitle_;
};
std::vector<Card> build_cards(const Json& snapshot) {
    std::vector<Card> cards;
    const auto sensors = snapshot.value("sensors", Json::object());
    const auto sensor_number = [&](const char* kind, const char* key, const char* unit) -> std::string {
        if (!sensors.contains(kind) || !sensors[kind].is_object())
            return {};
        const auto& value = sensors[kind];
        if (!value.contains(key) || !value[key].is_number())
            return {};
        const double number = value[key].get<double>();
        if (!std::isfinite(number))
            return {};
        std::string text = std::to_string(number);
        if (text.find('.') != std::string::npos) {
            while (!text.empty() && text.back() == '0')
                text.pop_back();
            if (!text.empty() && text.back() == '.')
                text.pop_back();
        }
        return text + unit;
    };
    const auto temperature = sensor_number("temperature", "celsius", "°C");
    const auto humidity = sensor_number("humidity", "percent", "%");
    if (!temperature.empty() || !humidity.empty()) {
        Card card{"weather", "环境", temperature.empty() ? "--" : temperature, {}};
        if (!humidity.empty())
            card.subtitle_ = "湿度 " + humidity;
        cards.push_back(std::move(card));
    }
    const auto unread = snapshot.value("unread_count", std::int64_t{});
    if (unread > 0) {
        Card card{"feed", "未读动态", std::to_string(unread) + " 条未读动态", "用语音说「看动态」即可收听"};
        cards.push_back(std::move(card));
    }
    const auto gateway = sensors.value("gateway", Json::object());
    if (gateway.is_object() && !gateway.empty()) {
        std::string on;
        for (const auto& [id, device] : gateway.items()) {
            (void)id;
            if (!device.is_object() || !device.value("on", false))
                continue;
            if (!on.empty())
                on += " · ";
            on += device.value("name", std::string("设备"));
        }
        if (!on.empty())
            cards.push_back(Card{"home", "家居", on, "当前开启的设备"});
    }
    const auto reply = snapshot.value("messages", Json::array());
    for (auto iterator = reply.rbegin(); iterator != reply.rend(); ++iterator)
        if (iterator->value("role", "") == "assistant") {
            const auto text = iterator->value("text", std::string{});
            if (!text.empty())
                cards.push_back(Card{"greet", "天依", text.size() > 60 ? text.substr(0, 60) + "…" : text, {}});
            break;
        }
    return cards;
}
std::string listening_state(const Json& snapshot) {
    if (snapshot.value("recording", false))
        return "正在听…";
    const auto state = snapshot.value("agent_state", std::string("unknown"));
    if (state == "listening" || state == "hearing")
        return "正在听…";
    if (state == "thinking" || state == "processing")
        return "正在想…";
    if (state == "speaking" || state == "talking" || state == "playing")
        return "正在说…";
    return {};
}
struct Carousel {
    std::vector<std::string> hidden_;
    std::size_t index_{};
    double elapsed_{};
    double last_time_{-1};
};
void draw_page_dots(
    const UiTheme& theme, ImVec2 minimum, ImVec2 maximum, std::size_t card_count, std::size_t active_index) {
    auto* draw = ImGui::GetWindowDrawList();
    // 分页圆点无需点击即可显示卡片数量。
    const float dot_size_px = theme.metric("carousel_dot_size"), dot_gap_px = theme.metric("carousel_dot_gap");
    const float total =
        static_cast<float>(card_count + 2) * dot_size_px + static_cast<float>(card_count - 1) * dot_gap_px;
    float x = (minimum.x + maximum.x - total) * 0.5f;
    for (std::size_t i = 0; i < card_count; ++i) {
        draw->AddRectFilled(ImVec2(x, maximum.y - theme.metric("carousel_dot_inset")),
                            ImVec2(x + (i == active_index ? dot_size_px * 3 : dot_size_px),
                                   maximum.y - theme.metric("carousel_dot_inset") + dot_size_px),
                            ImGui::GetColorU32(theme.color(i == active_index ? "accent_deep" : "border2")),
                            dot_size_px * 0.5f);
        x += (i == active_index ? dot_size_px * 3 : dot_size_px) + dot_gap_px;
    }
}
void draw_carousel(const Bridge& bridge, const std::shared_ptr<Carousel>& state, const Json& tokens, float width) {
    const UiTheme theme{bridge->theme(), tokens};
    const auto snapshot = bridge->snapshot();
    if (!logged_in(snapshot) &&
        bridge->layout().value("layout", Json::object()).value("layout_mode", "rail") == "voice") {
        detail::draw_pairing_card(theme, snapshot.value("pairing", Json::object()), true);
        return;
    }
    auto cards = build_cards(snapshot);
    cards.erase(std::remove_if(cards.begin(),
                               cards.end(),
                               [&](const Card& card) {
                                   return std::find(state->hidden_.begin(), state->hidden_.end(), card.id_) !=
                                          state->hidden_.end();
                               }),
                cards.end());
    const double now = ImGui::GetTime();
    const double delta = state->last_time_ < 0 ? 0 : std::max(0.0, now - state->last_time_);
    state->last_time_ = now;
    if (cards.empty()) {
        state->elapsed_ = 0;
        return;
    }
    if (state->index_ >= cards.size())
        state->index_ = 0;
    const double interval = theme.metric("carousel_seconds");
    if (cards.size() > 1 && interval > 0 && std::isfinite(interval)) {
        state->elapsed_ += delta;
        const auto steps = std::floor(state->elapsed_ / interval);
        state->index_ = (state->index_ + static_cast<std::size_t>(std::fmod(steps, cards.size()))) % cards.size();
        state->elapsed_ = std::fmod(state->elapsed_, interval);
    } else
        state->elapsed_ = 0;
    const auto& card = cards[state->index_];
    const float touch = theme.metric("touch_height");
    const float width_px = std::max(touch, width);
    const auto bounds = detail::draw_card_surface(theme, ImVec2(width_px, theme.metric("card_height")));
    const auto minimum = bounds.minimum;
    const auto maximum = bounds.maximum;
    auto* draw = ImGui::GetWindowDrawList();
    ImGui::PushFont(nullptr, theme.metric("font_size_aux"));
    draw->AddText(ImVec2(minimum.x + theme.metric("card_padding_x"), minimum.y + theme.metric("card_padding_y")),
                  ImGui::GetColorU32(theme.color("muted")),
                  card.title_.c_str());
    ImGui::PopFont();
    ImGui::PushFont(nullptr, theme.metric("font_size_subtitle"));
    const auto title_size = ImGui::CalcTextSize(card.title_.c_str());
    const auto body = card.body_.size() > 40 ? card.body_.substr(0, 40) + "…" : card.body_;
    draw->AddText(
        ImVec2(minimum.x + theme.metric("card_padding_x"), minimum.y + theme.metric("card_padding_y") + title_size.y),
        ImGui::GetColorU32(theme.color("ink")),
        body.c_str());
    ImGui::PopFont();
    if (!card.subtitle_.empty()) {
        ImGui::PushFont(nullptr, theme.metric("font_size_aux"));
        draw->AddText(ImVec2(minimum.x + theme.metric("card_padding_x"),
                             maximum.y - theme.metric("carousel_dot_inset") - theme.metric("inner_spacing_y") -
                                 ImGui::GetTextLineHeight()),
                      ImGui::GetColorU32(theme.color("ink2")),
                      card.subtitle_.c_str());
        ImGui::PopFont();
    }
    draw_page_dots(theme, minimum, maximum, cards.size(), state->index_);
}
void draw_voice(const Bridge& bridge, const Json& tokens, float width, float& level) {
    const UiTheme theme{bridge->theme(), tokens};
    const auto snapshot = bridge->snapshot();
    const auto state = listening_state(snapshot);
    if (state.empty())
        return;
    const float touch = theme.metric("touch_height");
    const float width_px = std::max(touch, width);
    const auto bounds = detail::draw_card_surface(theme, ImVec2(width_px, theme.metric("card_height")));
    const auto minimum = bounds.minimum;
    const auto maximum = bounds.maximum;
    auto* draw = ImGui::GetWindowDrawList();
    ImGui::PushFont(nullptr, theme.metric("font_size_subtitle"));
    const auto text_size = ImGui::CalcTextSize(state.c_str());
    draw->AddText(
        ImVec2(minimum.x + theme.metric("card_padding_x"), minimum.y + (maximum.y - minimum.y - text_size.y) * 0.5f),
        ImGui::GetColorU32(theme.color("ink")),
        state.c_str());
    ImGui::PopFont();
    const float target = detail::playback_level(snapshot);
    const float smoothing = theme.metric("voice_smoothing_seconds");
    level += (target - level) * (smoothing > 0 ? 1 - std::exp(-ImGui::GetIO().DeltaTime / smoothing) : 1.f);
    const int count = static_cast<int>(theme.metric("voice_bar_count"));
    const float bar = theme.metric("voice_bar_width"), gap = theme.metric("voice_bar_gap");
    const float start = maximum.x - theme.metric("card_padding_x") - count * (bar + gap);
    const detail::LevelWaveform waveform{ImVec2(start, (minimum.y + maximum.y) * 0.5f),
                                         count,
                                         bar + gap,
                                         bar,
                                         touch,
                                         bar * 0.5f,
                                         detail::kVoiceIdleAmplitude,
                                         0,
                                         true};
    detail::draw_level_waveform(theme, waveform, level, level > detail::kAudioLevelThreshold);
}

} // 匿名命名空间

void register_stage(IUiShellService& shell, Bridge bridge) {
    auto state = std::make_shared<Carousel>();

    auto carousel = descriptor(bridge, "builtin.stage.carousel", "待机轮播", UiSlot::StageWidget, 20);
    carousel.icon = "timer";
    carousel.custom_draw = [bridge, state](const Json& tokens, float width, float) {
        draw_carousel(bridge, state, tokens, width);
    };
    carousel.on_action = [bridge, state](const std::string& action, Json payload) {
        const auto id = payload.value("id", std::string{});
        if (action == "stage.carousel.hide" && !id.empty())
            state->hidden_.push_back(id);
        else if (action == "stage.carousel.show")
            state->hidden_.erase(std::remove(state->hidden_.begin(), state->hidden_.end(), id), state->hidden_.end());
        else if (action == "stage.carousel.next") {
            state->index_++;
            state->elapsed_ = 0;
        } else
            bridge->submit(action, std::move(payload));
    };
    shell.register_plugin(std::move(carousel));

    auto voice = descriptor(bridge, "builtin.stage.voice", "语音状态", UiSlot::StageWidget, 30);
    voice.icon = "mic";
    voice.custom_draw = [bridge, level = 0.f](const Json& tokens, float width, float) mutable {
        draw_voice(bridge, tokens, width, level);
    };
    shell.register_plugin(std::move(voice));
}
} // 命名空间 agentluo::ui_shell::builtin
