/**
 * 依赖主题声明、内核日志与 ImGui，校验主题令牌、加载系统字体并应用完整样式。
 */
#include <agentluo/contracts/json.hpp>
#include <agentluo/kernel/logger.hpp>
#include <algorithm>
#include <cmath>
#include <cstddef>
#include <fstream>
#include <stdexcept>
#include <string>
#include <ui_shell/theme.hpp>
#include <utility>

namespace agentluo::ui_shell {
namespace {
const Json& defaults() {
    static const auto value = Json::parse(
#include "theme_defaults.inc"
    );
    return value;
}
ImVec4 parse_color(const Json& value) {
    if (value.is_array() && value.size() == 4) {
        ImVec4 color;
        float* components[] = {&color.x, &color.y, &color.z, &color.w};
        for (std::size_t i = 0; i < 4; ++i) {
            *components[i] = value.at(i).get<float>();
            if (!std::isfinite(*components[i]) || *components[i] < 0 || *components[i] > 1)
                throw std::invalid_argument("theme color component outside 0..1");
        }
        return color;
    }
    const auto text = value.get<std::string>();
    if ((text.size() != 7 && text.size() != 9) || text.front() != '#')
        throw std::invalid_argument("theme color must be #RRGGBB or #RRGGBBAA");
    unsigned rgba_value = 0;
    for (std::size_t i = 1; i < text.size(); ++i) {
        const char character = text[i];
        const int digit = character >= '0' && character <= '9'   ? character - '0'
                          : character >= 'a' && character <= 'f' ? character - 'a' + 10
                          : character >= 'A' && character <= 'F' ? character - 'A' + 10
                                                                 : -1;
        if (digit < 0)
            throw std::invalid_argument("invalid theme hex color");
        rgba_value = (rgba_value << 4U) | static_cast<unsigned>(digit);
    }
    if (text.size() == 7)
        rgba_value = (rgba_value << 8U) | 255U;
    return ImVec4(float((rgba_value >> 24U) & 255U) / 255,
                  float((rgba_value >> 16U) & 255U) / 255,
                  float((rgba_value >> 8U) & 255U) / 255,
                  float(rgba_value & 255U) / 255);
}
bool valid_metric(const std::string& key, const Json& value) {
    if (!value.is_number())
        return false;
    const auto number = value.get<double>();
    if (!std::isfinite(number) || number < 0 || number > 4096)
        return false;
    if (key.ends_with("_ratio"))
        return number > 0 && number <= 1;
    if (key == "voice_bar_count")
        return number >= 1 && number <= 64 && std::floor(number) == number;
    if (key == "font_size")
        return number >= 8 && number <= 96;
    if (key.starts_with("font_size_"))
        return number >= 11 && number <= 96;
    if (key == "touch_height")
        return number >= 44;
    if (key == "touch_gap")
        return number >= 8;
    if (key == "carousel_seconds")
        return number >= 1 && number <= 120;
    if (key == "status_line_height")
        return number >= 20;
    if (key == "drawer_slide_seconds")
        return number <= 10;
    if (key == "plugin_scan_seconds")
        return number >= 1;
    if (key == "dock_item_width" || key == "dock_item_height" || key == "rail_width")
        return number >= 44;
    return true;
}
} // 匿名命名空间
ImVec4 UiTheme::color(const char* name) const {
    return parse_color(tokens.at("colors").at(name));
}
ImVec4 UiTheme::backdrop(const char* name) const {
    return parse_color(tokens.at("stage_backdrop").at(name));
}
float UiTheme::metric(const char* name) const {
    return tokens.at("metrics").at(name).get<float>();
}

ThemeCatalog::ThemeCatalog(const std::filesystem::path& path) {
    const auto& fallback = defaults();
    Json external;
    try {
        std::ifstream file(path);
        if (file)
            external = Json::parse(file);
    } catch (const Json::exception& error) {
        log(LogLevel::Warning, "ui_shell.theme", error.what());
    }
    font_candidates_ = fallback.at("font_candidates");
    if (external.is_object() && external.contains("font_candidates") && external["font_candidates"].is_array()) {
        Json candidates = Json::array();
        for (const auto& candidate : external["font_candidates"])
            if (candidate.is_string())
                candidates.push_back(candidate);
        for (const auto& candidate : font_candidates_)
            candidates.push_back(candidate);
        font_candidates_ = std::move(candidates);
    }
    for (const auto& [id, tokens] : fallback.at("themes").items())
        themes_.emplace(id, UiTheme{id, tokens});
    if (!external.is_object() || !external.contains("themes") || !external["themes"].is_object())
        return;
    for (const auto& [id, input] : external["themes"].items()) {
        if (!input.is_object())
            continue;
        auto tokens = themes_.contains(id) ? themes_.at(id).tokens : fallback.at("themes").at("light_tianyi");
        for (const auto* group : {"colors", "stage_backdrop"}) {
            if (input.contains(group) && input[group].is_object())
                for (const auto& [key, value] : input[group].items()) {
                    try {
                        (void)parse_color(value);
                        tokens[group][key] = value;
                    } catch (const std::exception& error) {
                        log(LogLevel::Warning, "ui_shell.theme", id + "." + key + ": " + error.what());
                    }
                }
        }
        if (input.contains("metrics") && input["metrics"].is_object()) {
            for (const auto& [key, value] : input["metrics"].items())
                if (valid_metric(key, value))
                    tokens["metrics"][key] = value;
                else
                    log(LogLevel::Warning, "ui_shell.theme", id + "." + key + ": invalid metric; using fallback");
        }
        themes_.insert_or_assign(id, UiTheme{id, std::move(tokens)});
    }
}
bool ThemeCatalog::contains(const std::string& id) const {
    return themes_.contains(id);
}
const UiTheme& ThemeCatalog::get(const std::string& id) const {
    auto iterator = themes_.find(id);
    return iterator != themes_.end() ? iterator->second : themes_.at("light_tianyi");
}
bool ThemeCatalog::load_system_font(const UiTheme& theme) const {
    if (!ImGui::GetCurrentContext())
        throw std::logic_error("font loading requires ImGui context");
    auto* atlas = ImGui::GetIO().Fonts;
    ImFontConfig font_config;
    font_config.Flags |= ImFontFlags_NoLoadError;
    for (const auto& candidate : font_candidates_) {
        const auto path = candidate.get<std::string>();
        std::error_code error_code;
        if (std::filesystem::is_regular_file(path, error_code) &&
            atlas->AddFontFromFileTTF(
                path.c_str(), theme.metric("font_size_body"), &font_config, atlas->GetGlyphRangesChineseFull()))
            return true;
    }
    if (atlas->Fonts.empty())
        atlas->AddFontDefault();
    return false;
}
namespace {
void apply_theme_colors(const UiTheme& theme) {
    auto& style = ImGui::GetStyle();
    // 初始化所有 ImGui 颜色，包括本项目图元未使用的颜色。
    for (auto& style_color : style.Colors)
        style_color = theme.color("subtle");
    const auto set = [&](ImGuiCol target, const char* token) {
        style.Colors[target] = theme.color(token);
    };
    set(ImGuiCol_Text, "ink");
    set(ImGuiCol_TextDisabled, "muted");
    set(ImGuiCol_WindowBg, "surface");
    set(ImGuiCol_ChildBg, "subtle");
    set(ImGuiCol_PopupBg, "surface");
    set(ImGuiCol_Border, "border");
    style.Colors[ImGuiCol_BorderShadow] = ImVec4(0, 0, 0, 0);
    set(ImGuiCol_FrameBg, "field_bg");
    set(ImGuiCol_FrameBgHovered, "btn_hover");
    set(ImGuiCol_FrameBgActive, "accent_tint");
    set(ImGuiCol_TitleBg, "rail_bg");
    set(ImGuiCol_TitleBgActive, "rail_bg");
    set(ImGuiCol_TitleBgCollapsed, "rail_bg");
    set(ImGuiCol_MenuBarBg, "rail_bg");
    set(ImGuiCol_ScrollbarBg, "subtle");
    set(ImGuiCol_ScrollbarGrab, "border2");
    set(ImGuiCol_ScrollbarGrabHovered, "muted");
    set(ImGuiCol_ScrollbarGrabActive, "accent");
    set(ImGuiCol_CheckMark, "accent_deep");
    set(ImGuiCol_SliderGrab, "accent");
    set(ImGuiCol_SliderGrabActive, "accent_hover");
    set(ImGuiCol_Button, "btn_bg");
    set(ImGuiCol_ButtonHovered, "btn_hover");
    set(ImGuiCol_ButtonActive, "accent_tint");
    set(ImGuiCol_Header, "accent_soft");
    set(ImGuiCol_HeaderHovered, "accent_tint");
    set(ImGuiCol_HeaderActive, "accent_tint");
    set(ImGuiCol_Separator, "sep");
    set(ImGuiCol_SeparatorHovered, "border2");
    set(ImGuiCol_SeparatorActive, "accent");
    set(ImGuiCol_ResizeGrip, "border");
    set(ImGuiCol_ResizeGripHovered, "accent");
    set(ImGuiCol_ResizeGripActive, "accent_hover");
    set(ImGuiCol_PlotLines, "accent_deep");
    set(ImGuiCol_PlotHistogram, "ok");
    set(ImGuiCol_TextSelectedBg, "accent_tint");
    set(ImGuiCol_TableBorderStrong, "border");
    set(ImGuiCol_TableBorderLight, "sep");
    set(ImGuiCol_TableHeaderBg, "rail_bg");
    set(ImGuiCol_Tab, "btn_bg");
    set(ImGuiCol_TabHovered, "accent_tint");
    set(ImGuiCol_ModalWindowDimBg, "modal_dim");
    set(ImGuiCol_TabSelected, "accent_tint");
    set(ImGuiCol_TabSelectedOverline, "accent");
    set(ImGuiCol_NavCursor, "accent");
}
} // 匿名命名空间
void UiTheme::apply() const {
    auto& style = ImGui::GetStyle();
    style.FontSizeBase = metric("font_size_body");
    apply_theme_colors(*this);
    style.WindowRounding = style.ChildRounding = style.PopupRounding = metric("card_rounding");
    style.FrameRounding = style.GrabRounding = style.TabRounding = metric("control_rounding");
    style.WindowBorderSize = style.ChildBorderSize = style.PopupBorderSize = style.FrameBorderSize =
        metric("border_width");
    style.WindowPadding = ImVec2(metric("window_padding_x"), metric("window_padding_y"));
    style.FramePadding = ImVec2(metric("frame_padding_x"), metric("frame_padding_y"));
    style.ItemSpacing = ImVec2(metric("item_spacing_x"), metric("item_spacing_y"));
    style.ItemInnerSpacing = ImVec2(metric("inner_spacing_x"), metric("inner_spacing_y"));
    style.WindowMinSize = ImVec2(1, 1);
}
} // 命名空间 agentluo::ui_shell
