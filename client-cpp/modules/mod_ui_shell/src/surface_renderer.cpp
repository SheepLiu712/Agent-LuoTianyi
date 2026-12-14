#include "shell_internal.hpp"
namespace agentluo::ui_shell {
using namespace detail;
namespace {
constexpr int qr_side = 29;
constexpr int quiet_zone = 4;
constexpr int qr_extent = qr_side + 2 * quiet_zone;

bool valid_pairing_matrix(const Json& pairing) {
    const auto rows = pairing.find("qr_matrix");
    if (pairing.value("qr_size", 0) != qr_side || rows == pairing.end() || !rows->is_array() || rows->size() != qr_side)
        return false;
    return std::all_of(rows->begin(), rows->end(), [](const Json& row) {
        if (!row.is_string())
            return false;
        const auto& bits = row.get_ref<const std::string&>();
        return bits.size() == qr_side && bits.find_first_not_of("01") == std::string::npos;
    });
}
void draw_pairing_matrix(const Json& rows, float pitch) {
    auto* draw = ImGui::GetWindowDrawList();
    const auto origin = ImGui::GetCursorScreenPos();
    const float x = std::round(origin.x), y = std::round(origin.y), side = qr_extent * pitch;
    // 二维码保持整数像素和标准黑白对比度，日夜主题共用四模块静区。
    draw->AddRectFilled({x, y}, {x + side, y + side}, IM_COL32_WHITE);
    for (int row = 0; row < qr_side; ++row) {
        const auto& bits = rows[row].get_ref<const std::string&>();
        for (int col = 0; col < qr_side; ++col) {
            if (bits[col] != '1')
                continue;
            const float left = x + (col + quiet_zone) * pitch, top = y + (row + quiet_zone) * pitch;
            draw->AddRectFilled({left, top}, {left + pitch, top + pitch}, IM_COL32_BLACK);
        }
    }
    ImGui::Dummy({side, side});
}
} // namespace

void detail::draw_pairing_card(const UiTheme& theme, const Json& pairing, bool voice) {
    const auto url = pairing.value("url", std::string{});
    const auto code = pairing.value("code", std::string{});
    const auto available = ImGui::GetContentRegionAvail();
    const float padding = theme.metric("card_padding_x");
    const float gap = theme.metric("item_spacing_y");
    const float width = std::max(1.f, available.x - 2 * padding);
    const float text_height = theme.metric("font_size_subtitle") + theme.metric("pairing_code_size") +
                              theme.metric("font_size_body") + 2 * gap;
    const float limit = theme.metric(voice ? "pairing_qr_max_size" : "pairing_qr_desktop_size");
    const bool horizontal = !voice || available.y < text_height + limit + 2 * padding + gap;
    const float room = horizontal ? std::min(width * 0.5f, available.y - 2 * padding) : width;
    const float pitch = std::floor(std::min(room, limit) / qr_extent);
    const bool show_qr = pitch >= 1 && valid_pairing_matrix(pairing);
    ColorScope background(ImGuiCol_ChildBg, theme.color("surface"));
    StyleScope inset(ImGuiStyleVar_WindowPadding, ImVec2(padding, theme.metric("card_padding_y")));
    const bool open = ImGui::BeginChild("##pairing_card",
                                        ImVec2(0, 0),
                                        ImGuiChildFlags_AutoResizeY | ImGuiChildFlags_Borders,
                                        ImGuiWindowFlags_NoScrollbar | ImGuiWindowFlags_NoScrollWithMouse);
    EndScope child{EndScope::Child};
    if (!open)
        return;
    const float side = qr_extent * pitch;
    if (show_qr) {
        if (!horizontal)
            ImGui::SetCursorPosX(ImGui::GetCursorPosX() + (width - side) * 0.5f);
        draw_pairing_matrix(pairing.at("qr_matrix"), pitch);
        if (horizontal) {
            ImGui::SameLine();
            ImGui::SetCursorPosY(ImGui::GetCursorPosY() + std::max(0.f, (side - text_height) * 0.5f));
        }
    }
    ImGui::BeginGroup();
    const float left = ImGui::GetCursorPosX();
    const auto line = [&](const char* text, float size, const char* color) {
        FontScope font(size);
        ColorScope ink(ImGuiCol_Text, theme.color(color));
        if (!horizontal)
            ImGui::SetCursorPosX(left + std::max(0.f, (width - ImGui::CalcTextSize(text).x) * 0.5f));
        ImGui::TextWrapped("%s", text);
    };
    line(pairing.value("paired", false) ? "手机已配对" : "手机扫码配对", theme.metric("font_size_subtitle"), "ink");
    if (url.empty() || code.empty())
        line("配对服务尚未接入", theme.metric("font_size_body"), "muted");
    else {
        line(url.c_str(), theme.metric("font_size_body"), "ink2");
        line(code.c_str(), theme.metric("pairing_code_size"), "accent_deep");
    }
    ImGui::EndGroup();
}
bool icon_button(const char* id, const std::string& icon_name, const UiTheme& theme, float size, bool active) {
    const bool clicked = ImGui::InvisibleButton(id, ImVec2(size, size));
    const bool hovered = ImGui::IsItemHovered();
    const bool held = ImGui::IsItemActive();
    const auto minimum = ImGui::GetItemRectMin(), maximum = ImGui::GetItemRectMax();
    auto* draw = ImGui::GetWindowDrawList();
    const float rounding = theme.metric("control_rounding");
    const ImVec4 background = active    ? theme.color("accent_tint")
                              : held    ? theme.color("accent_tint")
                              : hovered ? theme.color("btn_hover")
                                        : theme.color("btn_bg");
    const ImVec4 foreground = active ? theme.color("accent_deep") : hovered ? theme.color("ink") : theme.color("ink2");
    draw->AddRectFilled(minimum, maximum, ImGui::GetColorU32(background), rounding);
    draw_icon(draw,
              icon_name,
              ImVec2((minimum.x + maximum.x) * 0.5f, (minimum.y + maximum.y) * 0.5f),
              theme.metric("drawer_icon_size"),
              ImGui::GetColorU32(foreground),
              theme.metric("icon_stroke"));
    return clicked;
}
void UiShellCore::Impl::content(const PluginView& plugin, const UiTheme& theme, bool inspect_schema) {
    invoke(plugin.entry, [&](const UiPluginDescriptor& plugin_descriptor) {
        if (inspect_schema) {
            const auto schema = plugin_descriptor.schema_provider ? plugin_descriptor.schema_provider()
                                                                  : Json{{"plugin_id", plugin_descriptor.plugin_id}};
            if (UiSchemaRenderer::validate(schema))
                ImGui::TextWrapped("%s", schema.dump(2, ' ', false, Json::error_handler_t::replace).c_str());
        } else {
            if (plugin_descriptor.schema_provider)
                renderer_.render(plugin.entry->scope_,
                                 plugin_descriptor.schema_provider(),
                                 theme,
                                 [&](const std::string& action, const Json& payload) {
                                     if (plugin.entry->active_ && plugin_descriptor.on_action)
                                         plugin_descriptor.on_action(action, payload);
                                 });
            if (plugin.entry->active_ && plugin_descriptor.custom_draw) {
                const auto available = ImGui::GetContentRegionAvail();
                plugin_descriptor.custom_draw(theme.tokens, std::max(0.f, available.x), std::max(0.f, available.y));
            }
        }
    });
}
void UiShellCore::Impl::draw_stage_widgets(const RenderContext& context) {
    std::vector<const PluginView*> widgets;
    for (const auto& plugin : context.plugins)
        if (plugin.slot == UiSlot::StageWidget && plugin.effective())
            widgets.push_back(&plugin);
    if (context.voice && context.rects.has_content) {
        // 语音布局：舞台组件占用内容区并停靠短边。
        if (!widgets.empty()) {
            ImGui::SetNextWindowPos(ImVec2(context.rects.content_x, context.rects.content_y));
            ImGui::SetNextWindowSize(ImVec2(context.rects.content_width_px, context.rects.content_height_px));
            const bool open = ImGui::Begin("##ui_content", nullptr, kShellWindowFlags | ImGuiWindowFlags_NoBackground);
            EndScope window{EndScope::Window};
            if (open) {
                // 内容窗口本身不绘制装饰；各组件提供
                // 自己的卡片，因此空组件不会留下任何绘制内容。
                for (const auto* plugin : widgets) {
                    IdScope id(plugin->entry->scope_.c_str());
                    content(*plugin, context.theme);
                }
            }
        }
    } else if (!widgets.empty()) {
        const float widget_width_px =
            std::min(context.stage.width,
                     context.stage.width * context.theme.metric("widget_width_ratio") * context.stage.scale);
        const float widget_height_px =
            std::min(context.stage.height, context.theme.metric("widget_height") * static_cast<float>(widgets.size()));
        ImGui::SetNextWindowPos(
            ImVec2(context.stage.x + (context.stage.width - widget_width_px) / 2 + context.stage.offset_x,
                   context.stage.y + context.stage.height - widget_height_px + context.stage.offset_y));
        ImGui::SetNextWindowSize(ImVec2(std::max(1.f, widget_width_px), widget_height_px));
        const bool open =
            ImGui::Begin("##ui_stage_widgets", nullptr, kShellWindowFlags | ImGuiWindowFlags_NoBackground);
        EndScope window{EndScope::Window};
        if (open)
            for (const auto* plugin : widgets) {
                const bool child_open = ImGui::BeginChild(plugin->entry->scope_.c_str(),
                                                          ImVec2(0, context.theme.metric("widget_height")),
                                                          ImGuiChildFlags_Borders);
                EndScope child{EndScope::Child};
                if (child_open)
                    content(*plugin, context.theme);
            }
    }
}
void UiShellCore::Impl::draw_drawer_header(const RenderContext& context, UiShellCore& shell) {
    const auto& drawer_descriptor = context.displayed->entry->descriptor_;
    const float button_size_px = context.theme.metric("touch_height");
    const float button_gap_px = context.theme.metric("touch_gap");
    const float header_y_px = ImGui::GetCursorScreenPos().y;
    const float header_x_px = ImGui::GetCursorScreenPos().x;
    auto* draw = ImGui::GetWindowDrawList();
    draw_icon(draw,
              resolve_icon_name(drawer_descriptor, context.theme.id),
              ImVec2(header_x_px + context.theme.metric("drawer_title_icon_x"), header_y_px + button_size_px * 0.5f),
              context.theme.metric("dock_icon_size"),
              ImGui::GetColorU32(context.theme.color("accent_deep")),
              context.theme.metric("icon_stroke"));
    ImGui::SetCursorPosX(ImGui::GetCursorPosX() + context.theme.metric("drawer_title_x"));
    ImGui::PushFont(nullptr, context.theme.metric("font_size_body"));
    ImGui::SetCursorPosY(ImGui::GetCursorPosY() + (button_size_px - ImGui::GetTextLineHeight()) * 0.5f);
    ImGui::TextUnformatted(drawer_descriptor.title.c_str());
    ImGui::PopFont();
    ImGui::SameLine();
    const float right_edge = ImGui::GetCursorPosX() + ImGui::GetContentRegionAvail().x;
    ImGui::SetCursorPos(ImVec2(std::max(ImGui::GetCursorPosX(), right_edge - button_size_px * 2.f - button_gap_px),
                               ImGui::GetStyle().WindowPadding.y));
    if (icon_button("##drawer_inspect", "code", context.theme, button_size_px, inspect_))
        inspect_ = !inspect_;
    ImGui::SameLine(0.f, button_gap_px);
    if (icon_button("##drawer_close", "close", context.theme, button_size_px, false))
        shell.close_drawer();
    if (inspect_) {
        if (ImGui::Button(inspect_layout_ ? "查看 Schema" : "查看 ui_layout.json",
                          ImVec2(0, context.theme.metric("touch_height"))))
            inspect_layout_ = !inspect_layout_;
    }
}
void UiShellCore::Impl::draw_unsaved_banner(const RenderContext& context, UiShellCore& shell) {

    const float touch = context.theme.metric("touch_height");
    const float button_gap_px = context.theme.metric("touch_gap");
    ColorScope background(ImGuiCol_ChildBg, context.theme.color("warn_bg"));
    ColorScope border(ImGuiCol_Border, context.theme.color("warn_border"));
    ColorScope text_color(ImGuiCol_Text, context.theme.color("warn_ink"));
    StyleScope padding(ImGuiStyleVar_WindowPadding,
                       ImVec2(context.theme.metric("frame_padding_x"), context.theme.metric("inner_spacing_y")));
    const auto error = layout_.last_error();
    const float banner_height_px =
        touch + context.theme.metric("banner_gap") +
        (error.empty() ? 0.f : ImGui::GetTextLineHeight() + context.theme.metric("banner_gap"));
    const bool banner_open = ImGui::BeginChild("##unsaved", ImVec2(0, banner_height_px), ImGuiChildFlags_Borders);
    EndScope banner{EndScope::Child};
    if (banner_open) {
        ImGui::AlignTextToFramePadding();
        ImGui::TextUnformatted("布局已修改 · 未保存");
        ImGui::SameLine();
        const float available_width_px = ImGui::GetContentRegionAvail().x;
        const float pair_width_px = 2 * touch + 2 * button_gap_px + 2 * context.theme.metric("frame_padding_x");
        if (available_width_px > pair_width_px)
            ImGui::SetCursorPosX(ImGui::GetCursorPosX() + available_width_px - pair_width_px);
        {
            ButtonColors primary_colors(context.theme, "accent", "accent_ink", "accent_hover");
            if (ImGui::Button("保存", ImVec2(touch, touch))) {
                try {
                    shell.save_layout_config();
                } catch (const std::exception& error) {
                    log(LogLevel::Error, "ui_shell", error.what());
                }
            }
        }
        ImGui::SameLine(0.f, button_gap_px);
        if (ImGui::Button("放弃", ImVec2(touch, touch)))
            layout_.discard();
        // 触摸屏没有可靠的悬停操作，因此失败原因持续显示在屏幕上。
        if (!error.empty())
            ImGui::TextWrapped("%s", error.c_str());
    }
}
void UiShellCore::Impl::draw_drawer(const RenderContext& context, UiShellCore& shell) {
    if (context.displayed && drawer_fraction_ > 0) {
        ImGui::SetNextWindowPos(ImVec2(context.drawer_x_px, context.stage.y));
        ImGui::SetNextWindowSize(ImVec2(context.drawer_width_px, context.stage.height));
        const bool open = ImGui::Begin("##ui_shell_drawer", nullptr, kShellWindowFlags);
        EndScope window{EndScope::Window};
        if (open) {
            draw_drawer_header(context, shell);
            ImGui::Separator();
            const bool dirty = layout_.dirty();
            const float footer = dirty ? context.theme.metric("touch_height") + context.theme.metric("item_spacing_y") +
                                             context.theme.metric("touch_gap")
                                       : 0;
            {
                const bool body_open = ImGui::BeginChild(
                    "##drawer_body", ImVec2(0, std::max(1.f, ImGui::GetContentRegionAvail().y - footer)));
                EndScope body{EndScope::Child};
                if (body_open) {
                    if (inspect_ && inspect_layout_)
                        ImGui::TextWrapped("%s", shell.export_layout_config().dump(2).c_str());
                    else
                        content(*context.displayed, context.theme, inspect_);
                }
            }
            if (dirty) {
                draw_unsaved_banner(context, shell);
            }
        }
    }
}
void UiShellCore::Impl::draw_overlays(const RenderContext& context, UiShellCore& shell) {
    for (const auto& plugin : context.plugins) {
        if (!plugin.effective())
            continue;
        const auto& plugin_descriptor = plugin.entry->descriptor_;
        if (plugin.slot == UiSlot::Overlay ||
            (plugin.slot == UiSlot::DockOverlay && context.overlays.contains(plugin_descriptor.plugin_id))) {
            // 浮层会使舞台变暗；绝不能绘制不透明窗口
            // 遮住下方的 Live2D 图层。
            ColorScope background(ImGuiCol_WindowBg, context.theme.color("modal_dim"));
            ImGui::SetNextWindowPos(ImVec2(0, 0));
            ImGui::SetNextWindowSize(ImVec2(context.width_px, context.height_px));
            const auto name = "##ui_overlay/" + plugin.entry->scope_;
            const bool open = ImGui::Begin(name.c_str(), nullptr, kShellWindowFlags);
            EndScope window{EndScope::Window};
            if (open) {
                if (ImGui::Button("关闭", ImVec2(0, context.theme.metric("touch_height")))) {
                    if (plugin.slot == UiSlot::DockOverlay) {
                        std::lock_guard lock(state_->mutex_);
                        state_->overlays_.erase(plugin_descriptor.plugin_id);
                    } else if (plugin_descriptor.allow_hide)
                        shell.set_plugin_visible(plugin_descriptor.plugin_id, false);
                }
                content(plugin, context.theme);
            }
        }
    }
}
void UiShellCore::Impl::draw_modals(const RenderContext& context, UiShellCore& shell) {
    // 后端或插件消失时清理现有弹窗，否则
    // ImGui 会在旧模态 UI 隐藏后仍保留其输入屏障。
    std::string next_modal;
    for (const auto& plugin : context.plugins)
        if (plugin.effective() && plugin.slot == UiSlot::Modal) {
            next_modal = plugin.entry->descriptor_.title + "###ui_modal/" + plugin.entry->scope_;
            break;
        }
    if (!modal_name_.empty() && modal_name_ != next_modal && ImGui::IsPopupOpen(modal_name_.c_str())) {
        if (ImGui::BeginPopupModal(modal_name_.c_str(), nullptr, kShellWindowFlags)) {
            EndScope popup{EndScope::Popup};
            ImGui::CloseCurrentPopup();
        }
    }
    modal_name_ = next_modal;
    // 仅调度首个符合条件的模态窗口，避免可见模态窗口堆叠。
    for (const auto& plugin : context.plugins)
        if (plugin.effective() && plugin.slot == UiSlot::Modal) {
            const auto name = plugin.entry->descriptor_.title + "###ui_modal/" + plugin.entry->scope_;
            if (!ImGui::IsPopupOpen(name.c_str()))
                ImGui::OpenPopup(name.c_str());
            ImGui::SetNextWindowPos(
                ImVec2(context.width_px / 2, context.height_px / 2), ImGuiCond_Always, ImVec2(0.5f, 0.5f));
            ImGui::SetNextWindowSize(ImVec2(context.width_px * context.theme.metric("modal_width_ratio"),
                                            context.height_px * context.theme.metric("modal_height_ratio")));
            bool open = true;
            if (ImGui::BeginPopupModal(name.c_str(),
                                       plugin.entry->descriptor_.allow_hide ? &open : nullptr,
                                       kShellWindowFlags & ~ImGuiWindowFlags_NoTitleBar)) {
                EndScope popup{EndScope::Popup};
                if (!open) {
                    shell.set_plugin_visible(plugin.entry->descriptor_.plugin_id, false);
                    ImGui::CloseCurrentPopup();
                } else
                    content(plugin, context.theme);
            }
            if (!open && shell.is_plugin_visible(plugin.entry->descriptor_.plugin_id))
                shell.set_plugin_visible(plugin.entry->descriptor_.plugin_id, false);
            break;
        }
}
} // namespace agentluo::ui_shell
