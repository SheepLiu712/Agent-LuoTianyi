#include "shell_internal.hpp"
namespace agentluo::ui_shell {
using namespace detail;
std::string resolve_icon_name(const UiPluginDescriptor& plugin_descriptor, const std::string& theme_id) {
    if (plugin_descriptor.plugin_id == "builtin.hud.theme")
        return theme_id == "dark_moonlight" ? "moon" : "sun";
    if (!plugin_descriptor.icon.empty())
        return plugin_descriptor.icon;
    if (plugin_descriptor.plugin_id == "builtin.chat")
        return "chat";
    if (plugin_descriptor.plugin_id == "builtin.dynamics")
        return "dynamics";
    if (plugin_descriptor.plugin_id == "builtin.call")
        return "call";
    if (plugin_descriptor.plugin_id == "builtin.sensors" || plugin_descriptor.plugin_id == "builtin.hud.sensors")
        return "sensors";
    if (plugin_descriptor.plugin_id == "builtin.settings")
        return "settings";
    if (plugin_descriptor.plugin_id == "builtin.hud.clock")
        return "clock";
    if (plugin_descriptor.plugin_id == "builtin.hud.health")
        return "health";
    if (plugin_descriptor.plugin_id == "builtin.hud.auth")
        return "user";
    return "plugins";
}
std::string utf8_prefix(const std::string& text, std::size_t max_chars) {
    std::size_t bytes = 0, chars = 0;
    while (bytes < text.size() && chars < max_chars) {
        const unsigned char byte = static_cast<unsigned char>(text[bytes]);
        std::size_t step = (byte < 0x80) ? 1 : (byte < 0xE0) ? 2 : (byte < 0xF0) ? 3 : 4;
        if (bytes + step > text.size())
            break;
        bytes += step;
        ++chars;
    }
    return text.substr(0, bytes);
}
std::string navigation_short_label(const UiPluginDescriptor& plugin_descriptor) {
    if (plugin_descriptor.plugin_id == "builtin.chat")
        return "聊天";
    if (plugin_descriptor.plugin_id == "builtin.dynamics")
        return "动态";
    if (plugin_descriptor.plugin_id == "builtin.call")
        return "通话";
    if (plugin_descriptor.plugin_id == "builtin.sensors")
        return "家居";
    if (plugin_descriptor.plugin_id == "builtin.settings")
        return "设置";
    if (plugin_descriptor.plugin_id == "thirdparty.pomodoro")
        return "番茄";
    return utf8_prefix(plugin_descriptor.title, 3);
}
// 按 `font_size` 裁剪 UTF-8 文本以适配 `max_width`，截断时追加省略号。
std::string elide_to_width(const std::string& text, float font_size, float max_width) {
    if (max_width <= 0.f)
        return {};
    FontScope font(font_size);
    const auto fits = [&](const std::string& candidate) {
        return ImGui::CalcTextSize(candidate.c_str()).x <= max_width;
    };
    if (fits(text)) {
        return text;
    }
    static const std::string ellipsis = "\xE2\x80\xA6";
    std::size_t bytes = 0, chars = 0;
    std::string result;
    while (bytes < text.size() && chars < 64) {
        const unsigned char byte = static_cast<unsigned char>(text[bytes]);
        const std::size_t step = (byte < 0x80) ? 1 : (byte < 0xE0) ? 2 : (byte < 0xF0) ? 3 : 4;
        if (bytes + step > text.size())
            break;
        std::string candidate = result + text.substr(bytes, step) + ellipsis;
        if (!fits(candidate))
            break;
        result += text.substr(bytes, step);
        bytes += step;
        ++chars;
    }
    return result.empty() ? std::string{} : result + ellipsis;
}
void UiShellCore::Impl::activate_plugin(const PluginView& plugin, UiShellCore& shell) {
    const auto& id = plugin.entry->descriptor_.plugin_id;
    if (plugin.slot == UiSlot::DockDrawer) {
        if (shell.active_drawer() == id)
            shell.close_drawer();
        else
            shell.open_drawer(id);
    } else {
        std::lock_guard lock(state_->mutex_);
        if (state_->overlays_.contains(id))
            state_->overlays_.erase(id);
        else {
            state_->overlays_.insert(id);
            state_->activations_.push_back(plugin.entry);
        }
    }
}
void UiShellCore::Impl::draw_navigation_badge(const RenderContext& context,
                                              const std::string& badge,
                                              ImVec2 minimum,
                                              ImVec2 maximum) {
    auto* draw = ImGui::GetWindowDrawList();

    ImGui::PushFont(nullptr, context.theme.metric("font_size_aux"));
    const auto badge_size = ImGui::CalcTextSize(badge.c_str());
    const float badge_height_px = context.theme.metric("badge_height");
    const float badge_width_px = std::max(badge_height_px, badge_size.x + context.theme.metric("badge_padding"));
    const ImVec2 left_plugin(maximum.x - badge_width_px - context.theme.metric("badge_border"),
                             minimum.y + context.theme.metric("badge_border")),
        right_plugin(left_plugin.x + badge_width_px, left_plugin.y + badge_height_px);
    draw->AddRectFilled(ImVec2(left_plugin.x - context.theme.metric("badge_border"),
                               left_plugin.y - context.theme.metric("badge_border")),
                        ImVec2(right_plugin.x + context.theme.metric("badge_border"),
                               right_plugin.y + context.theme.metric("badge_border")),
                        ImGui::GetColorU32(context.theme.color("rail_bg")),
                        badge_height_px * 0.5f + context.theme.metric("badge_border"));
    draw->AddRectFilled(
        left_plugin, right_plugin, ImGui::GetColorU32(context.theme.color("badge_bg")), badge_height_px * 0.5f);
    draw->AddText(ImVec2(left_plugin.x + (badge_width_px - badge_size.x) * 0.5f,
                         left_plugin.y + (badge_height_px - badge_size.y) * 0.5f),
                  ImGui::GetColorU32(context.theme.color("badge_ink")),
                  badge.c_str());
    ImGui::PopFont();
}
void UiShellCore::Impl::draw_navigation_indicator(const RenderContext& context,
                                                  ImVec2 minimum,
                                                  ImVec2 maximum,
                                                  float x) {
    auto* draw = ImGui::GetWindowDrawList();

    const float bar_thickness_px = context.theme.metric("indicator_width");
    const float bar_length_px = context.theme.metric("indicator_length");
    if (context.vertical) {
        const float bar_x_px =
            context.config.dock_position == "left" ? x : (x + context.rail_width_px - bar_thickness_px);
        const float bar_y_px = (minimum.y + maximum.y - bar_length_px) * 0.5f;
        draw->AddRectFilled(ImVec2(bar_x_px, bar_y_px),
                            ImVec2(bar_x_px + bar_thickness_px, bar_y_px + bar_length_px),
                            ImGui::GetColorU32(context.theme.color("accent")),
                            bar_thickness_px);
    } else {
        const float bar_x_px = (minimum.x + maximum.x - bar_length_px) * 0.5f;
        draw->AddRectFilled(ImVec2(bar_x_px, maximum.y - bar_thickness_px),
                            ImVec2(bar_x_px + bar_length_px, maximum.y),
                            ImGui::GetColorU32(context.theme.color("accent")),
                            bar_thickness_px);
    }
}
void UiShellCore::Impl::draw_navigation_background(const RenderContext& context,
                                                   const UiPluginDescriptor& plugin_descriptor,
                                                   bool selected,
                                                   bool hovered,
                                                   ImVec2 minimum,
                                                   ImVec2 maximum) {
    auto* draw = ImGui::GetWindowDrawList();
    const float item_rounding_px = context.theme.metric("dock_rounding");
    if (plugin_descriptor.hero) {
        const ImVec4 fill = hovered ? context.theme.color("accent_hover") : context.theme.color("accent");
        draw->AddRectFilled(minimum, maximum, ImGui::GetColorU32(fill), item_rounding_px);
    } else if (selected) {
        draw->AddRectFilled(minimum, maximum, ImGui::GetColorU32(context.theme.color("accent_tint")), item_rounding_px);
    } else if (hovered) {
        draw->AddRectFilled(minimum, maximum, ImGui::GetColorU32(context.theme.color("btn_bg")), item_rounding_px);
    }
    if (plugin_descriptor.source == "thirdparty_json" && !plugin_descriptor.hero && !selected) {
        ImVec4 accent_dim = context.theme.color("accent");
        accent_dim.w = 0.55f;
        draw->AddRect(minimum,
                      maximum,
                      ImGui::GetColorU32(accent_dim),
                      item_rounding_px,
                      0,
                      context.theme.metric("border_width"));
    }
}
void UiShellCore::Impl::draw_navigation_item(const RenderContext& context,
                                             UiShellCore& shell,
                                             const PluginView& plugin,
                                             float item_width_px,
                                             float item_height_px,
                                             float x) {
    auto* draw = ImGui::GetWindowDrawList();
    const auto& plugin_descriptor = plugin.entry->descriptor_;
    IdScope id(plugin.entry->scope_.c_str());
    const bool selected =
        context.drawer == plugin_descriptor.plugin_id || context.overlays.contains(plugin_descriptor.plugin_id);
    std::string badge;
    invoke(plugin.entry, [&](const auto& descriptor) {
        if (descriptor.badge_provider)
            badge = descriptor.badge_provider();
    });
    if (ImGui::InvisibleButton("##nav_item", ImVec2(item_width_px, item_height_px))) {
        try {
            activate_plugin(plugin, shell);
        } catch (const std::exception& error) {
            log(LogLevel::Warning, "ui_shell", error.what());
        }
    }
    const bool hovered = ImGui::IsItemHovered();
    const auto minimum = ImGui::GetItemRectMin(), maximum = ImGui::GetItemRectMax();
    draw_navigation_background(context, plugin_descriptor, selected, hovered, minimum, maximum);
    const ImVec4 foreground = plugin_descriptor.hero ? context.theme.color("accent_ink")
                              : selected             ? context.theme.color("accent_deep")
                              : hovered              ? context.theme.color("ink")
                                                     : context.theme.color("ink2");
    const ImU32 foreground_color = ImGui::GetColorU32(foreground);
    const float center_x_px = (minimum.x + maximum.x) * 0.5f;
    draw_icon(draw,
              resolve_icon_name(plugin_descriptor, context.theme.id),
              ImVec2(center_x_px, minimum.y + context.theme.metric("dock_icon_y")),
              context.theme.metric("dock_icon_size"),
              foreground_color,
              context.theme.metric("icon_stroke"));
    const std::string short_label = navigation_short_label(plugin_descriptor);
    ImGui::PushFont(nullptr, context.theme.metric("font_size_aux"));
    const auto label_size = ImGui::CalcTextSize(short_label.c_str());
    draw->AddText(ImVec2(center_x_px - label_size.x * 0.5f, minimum.y + context.theme.metric("dock_label_y")),
                  foreground_color,
                  short_label.c_str());
    ImGui::PopFont();
    if (selected) {
        draw_navigation_indicator(context, minimum, maximum, x);
    }
    if (!badge.empty()) {
        draw_navigation_badge(context, badge, minimum, maximum);
    }
}
void UiShellCore::Impl::draw_navigation(const RenderContext& context, UiShellCore& shell) {
    if (!context.navigation.empty()) {
        const float item_width_px = context.theme.metric("dock_item_width");
        const float item_height_px =
            std::max(context.theme.metric("touch_height"), context.theme.metric("dock_item_height"));
        const float navigation_gap_px = context.theme.metric("touch_gap");
        const float x = context.dock_pos.x;
        ImGui::SetNextWindowPos(context.dock_pos);
        ImGui::SetNextWindowSize(context.dock_size);
        ColorScope background(ImGuiCol_WindowBg, context.theme.color("rail_bg"));
        StyleScope rounding(ImGuiStyleVar_WindowRounding,
                            context.vertical ? 0.f : context.theme.metric("card_rounding"));
        StyleScope border_sz(ImGuiStyleVar_WindowBorderSize,
                             context.vertical ? 0.f : context.theme.metric("border_width"));
        StyleScope win_pad(ImGuiStyleVar_WindowPadding, context.dock_padding);
        StyleScope spacing(ImGuiStyleVar_ItemSpacing, ImVec2(navigation_gap_px, navigation_gap_px));
        const bool open = ImGui::Begin("##ui_shell_dock",
                                       nullptr,
                                       kShellWindowFlags | (context.vertical ? ImGuiWindowFlags_NoScrollbar
                                                                             : ImGuiWindowFlags_HorizontalScrollbar));
        EndScope window{EndScope::Window};
        if (open) {
            auto* draw = ImGui::GetWindowDrawList();
            if (context.vertical) {
                const float separator_x_px =
                    context.config.dock_position == "left" ? x + context.rail_width_px - 0.5f : x + 0.5f;
                draw->AddLine(ImVec2(separator_x_px, 0.f),
                              ImVec2(separator_x_px, context.height_px),
                              ImGui::GetColorU32(context.theme.color("border")),
                              context.theme.metric("border_width"));
            }
            int index = 0;
            for (const auto* plugin : context.navigation) {
                if (index++ && !context.vertical)
                    ImGui::SameLine();
                draw_navigation_item(context, shell, *plugin, item_width_px, item_height_px, x);
            }
        }
    }
}
std::string UiShellCore::Impl::hud_text(const PluginView& plugin) {
    std::string value = plugin.entry->descriptor_.title;
    invoke(plugin.entry, [&](const auto& descriptor) {
        if (descriptor.hud_text_provider)
            value = descriptor.hud_text_provider();
    });
    return value;
}
void UiShellCore::Impl::draw_voice_status(const RenderContext& context) {

    const float line_height_px = context.rects.status_height_px;
    ImGui::SetNextWindowPos(ImVec2(context.rects.status_x, context.rects.status_y));
    ImGui::SetNextWindowSize(ImVec2(context.rects.status_width_px, line_height_px));
    StyleScope win_pad(ImGuiStyleVar_WindowPadding, ImVec2(0.f, 0.f));
    const bool open = ImGui::Begin(
        "##ui_status_line", nullptr, kShellWindowFlags | ImGuiWindowFlags_NoBackground | ImGuiWindowFlags_NoScrollbar);
    EndScope window{EndScope::Window};
    if (open) {
        auto* draw = ImGui::GetWindowDrawList();
        const auto origin = ImGui::GetCursorScreenPos();
        const float middle_y_px = origin.y + line_height_px * 0.5f;
        float x = origin.x;
        const float available_width_px = std::max(1.f, context.rects.status_width_px);
        ImGui::PushFont(nullptr, context.theme.metric("font_size_aux"));
        bool first = true;
        for (const auto& plugin : context.plugins) {
            if ((plugin.slot != UiSlot::HudLeft && plugin.slot != UiSlot::HudRight) || !plugin.effective())
                continue;
            const auto& plugin_descriptor = plugin.entry->descriptor_;
            if (plugin_descriptor.custom_draw && !plugin_descriptor.hud_text_provider)
                continue;
            std::string value = hud_text(plugin);
            const bool signed_out = plugin_descriptor.plugin_id == "builtin.hud.auth" && value.empty();
            if (signed_out)
                value = "未登录";
            if (value.empty())
                continue;
            const float dot = context.theme.metric("status_dot_size");
            const float text_width_px = ImGui::CalcTextSize(value.c_str()).x;
            const float need =
                (first ? 0.f : context.gap_px) + dot + context.theme.metric("inner_spacing_x") + text_width_px;
            if (x - origin.x + need > available_width_px) {
                value = elide_to_width(value,
                                       context.theme.metric("font_size_aux"),
                                       available_width_px - (x - origin.x) - context.gap_px - dot -
                                           context.theme.metric("inner_spacing_x"));
                if (value.empty())
                    break;
            }
            if (!first)
                x += context.gap_px;
            if (context.config.navigation != "none" && plugin_descriptor.on_activate) {
                IdScope id(plugin.entry->scope_.c_str());
                ImGui::SetCursorScreenPos(ImVec2(x, origin.y));
                if (ImGui::InvisibleButton(
                        "##status_action",
                        ImVec2(dot + context.theme.metric("inner_spacing_x") + ImGui::CalcTextSize(value.c_str()).x,
                               line_height_px)))
                    invoke(plugin.entry, [](const UiPluginDescriptor& descriptor) {
                        descriptor.on_activate();
                    });
            }
            draw_status_dot(draw,
                            ImVec2(x + dot * 0.5f, middle_y_px),
                            dot * 0.5f,
                            ImGui::GetColorU32(context.theme.color(signed_out ? "warn" : "ok")),
                            true);
            x += dot + context.theme.metric("inner_spacing_x");
            const auto text_size = ImGui::CalcTextSize(value.c_str());
            draw->AddText(ImVec2(x, middle_y_px - text_size.y * 0.5f),
                          ImGui::GetColorU32(context.theme.color("ink2")),
                          value.c_str());
            x += text_size.x;
            first = false;
        }
        ImGui::PopFont();
    }
}
std::vector<UiShellCore::Impl::HudEntry> UiShellCore::Impl::collect_hud_items(const RenderContext& context,
                                                                              UiSlot slot,
                                                                              float pill_height_px,
                                                                              float icon_size_px) {
    std::vector<HudEntry> items;
    for (const auto& plugin : context.plugins)
        if (plugin.slot == slot && plugin.effective()) {
            const auto& plugin_descriptor = plugin.entry->descriptor_;
            if (plugin_descriptor.custom_draw ||
                (plugin_descriptor.schema_provider && !plugin_descriptor.hud_text_provider)) {
                items.push_back({&plugin, true, {}, {}, 0.f});
                continue;
            }
            std::string value = hud_text(plugin);
            if (plugin_descriptor.plugin_id == "builtin.hud.auth" && value.empty())
                value = "登录";
            const std::string icon = resolve_icon_name(plugin_descriptor, context.theme.id);
            float pill_width_px = pill_height_px;
            if (!value.empty()) {
                ImGui::PushFont(nullptr, context.theme.metric("font_size_aux"));
                const float text_width_px = ImGui::CalcTextSize(value.c_str()).x;
                ImGui::PopFont();
                pill_width_px = std::max(pill_height_px,
                                         context.theme.metric("hud_padding_x") + icon_size_px +
                                             context.theme.metric("hud_icon_gap") + text_width_px +
                                             context.theme.metric("hud_padding_x"));
            }
            items.push_back({&plugin, false, std::move(value), icon, pill_width_px});
        }

    return items;
}
void UiShellCore::Impl::draw_hud_pill(const RenderContext& context,
                                      const HudEntry& item,
                                      float pill_height_px,
                                      float icon_size_px) {
    const auto& plugin = *item.plugin;
    IdScope id(plugin.entry->scope_.c_str());
    if (ImGui::InvisibleButton("##hud_pill", ImVec2(item.pill_w, pill_height_px))) {
        std::lock_guard lock(state_->mutex_);
        state_->activations_.push_back(plugin.entry);
    }
    const bool hovered = ImGui::IsItemHovered();
    const auto minimum = ImGui::GetItemRectMin(), maximum = ImGui::GetItemRectMax();
    auto* draw = ImGui::GetWindowDrawList();
    const float rects = context.theme.metric("control_rounding");
    draw->AddRectFilled(
        minimum, maximum, ImGui::GetColorU32(context.theme.color(hovered ? "btn_bg" : "surface")), rects);
    draw->AddRect(minimum,
                  maximum,
                  ImGui::GetColorU32(context.theme.color(hovered ? "border2" : "border")),
                  rects,
                  0,
                  context.theme.metric("border_width"));
    const ImU32 foreground_color = ImGui::GetColorU32(context.theme.color("ink"));
    const ImU32 icon_color = ImGui::GetColorU32(
        context.theme.color(plugin.entry->descriptor_.plugin_id == "builtin.hud.theme" ? "accent_deep" : "ink2"));
    const float center_y_px = (minimum.y + maximum.y) * 0.5f;
    if (item.label.empty()) {
        draw_icon(draw,
                  item.icon,
                  ImVec2((minimum.x + maximum.x) * 0.5f, center_y_px),
                  context.theme.metric("hud_single_icon_size"),
                  icon_color,
                  context.theme.metric("icon_stroke"));
    } else {
        draw_icon(draw,
                  item.icon,
                  ImVec2(minimum.x + context.theme.metric("hud_padding_x") + icon_size_px * 0.5f, center_y_px),
                  icon_size_px,
                  icon_color,
                  context.theme.metric("icon_stroke"));
        ImGui::PushFont(nullptr, context.theme.metric("font_size_aux"));
        const auto text_size = ImGui::CalcTextSize(item.label.c_str());
        draw->AddText(ImVec2(minimum.x + context.theme.metric("hud_padding_x") + icon_size_px +
                                 context.theme.metric("hud_icon_gap"),
                             center_y_px - text_size.y * 0.5f),
                      foreground_color,
                      item.label.c_str());
        ImGui::PopFont();
    }
}
void UiShellCore::Impl::draw_hud_slot(const RenderContext& context, UiSlot slot) {

    const bool is_right = (slot == UiSlot::HudRight);
    const float area_width_px = std::max(1.f, (context.hud_width_px - context.gap_px) * 0.5f);
    const float x = is_right ? context.hud_left_px + context.hud_width_px - area_width_px : context.hud_left_px;
    ImGui::SetNextWindowPos(ImVec2(x, context.hud_y_px));
    ImGui::SetNextWindowSize(ImVec2(area_width_px, context.hud_area_height_px));
    StyleScope win_pad(ImGuiStyleVar_WindowPadding, ImVec2(0.f, 0.f));
    StyleScope spacing(ImGuiStyleVar_ItemSpacing,
                       ImVec2(context.theme.metric("touch_gap"), context.theme.metric("inner_spacing_x")));
    const bool open = ImGui::Begin(is_right ? "##ui_hud_right" : "##ui_hud_left",
                                   nullptr,
                                   kShellWindowFlags | ImGuiWindowFlags_NoBackground | ImGuiWindowFlags_NoScrollbar);
    EndScope window{EndScope::Window};
    if (!open)
        return;

    const float pill_height_px = context.theme.metric("touch_height");
    const float icon_size_px = context.theme.metric("hud_icon_size");
    const auto items = collect_hud_items(context, slot, pill_height_px, icon_size_px);
    if (is_right) {
        float total_width_px = 0.f;
        for (std::size_t index = 0; index < items.size(); ++index) {
            if (items[index].custom)
                continue;
            if (total_width_px > 0.f)
                total_width_px += context.theme.metric("touch_gap");
            total_width_px += items[index].pill_w;
        }
        const float available_width_px = ImGui::GetContentRegionAvail().x;
        if (total_width_px > 0.f && available_width_px > total_width_px)
            ImGui::SetCursorPosX(ImGui::GetCursorPosX() + (available_width_px - total_width_px));
    }
    bool first = true;
    for (const auto& item : items) {
        const auto& plugin = *item.plugin;
        if (!first)
            ImGui::SameLine();
        first = false;
        if (item.custom) {
            content(plugin, context.theme);
            continue;
        }
        draw_hud_pill(context, item, pill_height_px, icon_size_px);
    }
}
void UiShellCore::Impl::draw_hud(const RenderContext& context) {
    if (context.voice) {
        draw_voice_status(context);
        return;
    }
    for (const auto slot : {UiSlot::HudLeft, UiSlot::HudRight}) {
        draw_hud_slot(context, slot);
    }
}
} // namespace agentluo::ui_shell
