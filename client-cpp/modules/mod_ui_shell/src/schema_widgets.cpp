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
namespace {
std::string text(const Json& node, const char* key, const std::string& fallback = {}) {
    auto iterator = node.find(key);
    return iterator == node.end() || iterator->is_null() ? fallback
           : iterator->is_string()                       ? iterator->get<std::string>()
                                                         : iterator->dump();
}
const Json& array_at(const Json& node, const char* key) {
    static const Json empty = Json::array();
    auto iterator = node.find(key);
    return iterator != node.end() && iterator->is_array() ? *iterator : empty;
}
void label(const std::string& value) {
    ImGui::TextUnformatted(value.c_str());
}
void wrapped(const std::string& value) {
    ImGui::TextWrapped("%s", value.c_str());
}
void muted(const UiTheme& theme, const std::string& value) {
    ColorScope color(ImGuiCol_Text, theme.color("muted"));
    wrapped(value);
}
bool edit(const UiTheme& theme,
          std::vector<char>& buffer,
          const std::string& hint,
          bool secret,
          bool multiline,
          float height,
          bool commit = false) {
    ImGui::SetNextItemWidth(-1);
    ImGuiInputTextFlags flags = secret ? ImGuiInputTextFlags_Password : ImGuiInputTextFlags_None;
    if (commit)
        flags = static_cast<ImGuiInputTextFlags>(flags | ImGuiInputTextFlags_EnterReturnsTrue);
    // 单行字段增高到适合触控的高度；多行字段保留请求高度。
    const float padding_y_px =
        std::max(ImGui::GetStyle().FramePadding.y, (theme.metric("touch_height") - ImGui::GetTextLineHeight()) * 0.5f);
    StyleScope padding(ImGuiStyleVar_FramePadding, ImVec2(ImGui::GetStyle().FramePadding.x, padding_y_px));
    const bool result =
        multiline ? ImGui::InputTextMultiline("##value", buffer.data(), buffer.size(), ImVec2(-1, height), flags)
                  : ImGui::InputTextWithHint("##value", hint.c_str(), buffer.data(), buffer.size(), flags);
    return result;
}
struct Card {
    bool open;
    ColorScope background;
    StyleScope padding;
    explicit Card(const UiTheme& theme)
        : background(ImGuiCol_ChildBg, theme.color("surface")),
          padding(ImGuiStyleVar_WindowPadding,
                  ImVec2(theme.metric("window_padding_x"), theme.metric("window_padding_y"))) {
        open = ImGui::BeginChild("##card",
                                 ImVec2(0, 0),
                                 ImGuiChildFlags_Borders | ImGuiChildFlags_AutoResizeY,
                                 ImGuiWindowFlags_NoScrollbar | ImGuiWindowFlags_NoScrollWithMouse);
    }
    ~Card() {
        ImGui::EndChild();
    }
};
bool button(const std::string& title, const UiTheme& theme, bool primary = false) {
    ColorScope background(ImGuiCol_Button, theme.color(primary ? "accent" : "btn_bg"));
    ColorScope hover(ImGuiCol_ButtonHovered, theme.color(primary ? "accent_hover" : "btn_hover"));
    ColorScope text_color(ImGuiCol_Text, theme.color(primary ? "accent_ink" : "ink"));
    StyleScope border(ImGuiStyleVar_FrameBorderSize, theme.metric("border_width"));
    const float touch = theme.metric("touch_height");
    // 宽度不能小于手指：短标签曾产生约 40px 宽的按钮。
    const float min_width_px = touch + 2 * theme.metric("frame_padding_x");
    const float text_width_px = ImGui::CalcTextSize(title.c_str()).x;
    return ImGui::Button(
        title.c_str(),
        ImVec2(std::max(min_width_px, text_width_px + 2 * theme.metric("frame_padding_x") + 8.f), touch));
}
} // 匿名命名空间
void UiSchemaRenderer::blocks(const std::string& scope,
                              const std::string& path,
                              const Json& nodes,
                              const UiTheme& theme,
                              std::vector<Pending>& pending,
                              unsigned depth) {
    std::size_t index = 0;
    for (const auto& node : nodes) {
        const auto key = path + "/" + text(node, "id", std::to_string(index++));
        block(scope, key, node, theme, pending, depth + 1);
    }
}
struct UiSchemaRenderer::BlockContext {
    const std::string& scope_;
    const std::string& path_;
    const Json& node_;
    const UiTheme& theme_;
    std::vector<Pending>& pending_;
    unsigned depth_;
    std::string type_;
    void emit(const Json& action_node, Json payload = Json::object()) {
        if (pending_.size() >= 32)
            return;
        static const Json empty = Json::object();
        const auto declared = action_node.find("payload");
        const auto& declared_payload = declared == action_node.end() ? empty : *declared;
        const auto payload_cost = json_memory_cost(payload, kMaxUiDocumentBytes);
        const auto declared_cost = json_memory_cost(declared_payload, kMaxUiDocumentBytes);
        std::size_t pending_bytes = 0;
        for (const auto& event : pending_)
            pending_bytes += 2 * (event.action_.size() + json_memory_cost(event.payload_, kMaxUiDocumentBytes)) + 128;
        const auto action_name = text(action_node, "action");
        if (2 * (payload_cost + declared_cost + action_name.size()) + 128 > kMaxUiDocumentBytes - pending_bytes)
            return;
        auto base = action_node.value("payload", Json::object());
        if (base.is_object() && payload.is_object()) {
            base.update(payload);
            payload = std::move(base);
        } else if (payload.empty())
            payload = std::move(base);
        pending_.push_back({action_name, std::move(payload)});
    }
};
void UiSchemaRenderer::draw_toggle(BlockContext& context, const Json& item, const std::string& key) {

    auto* input_state = input(context.scope_, key, item.value("on", false));
    if (!input_state)
        return;
    auto& state = *input_state;
    // 开关反映提供方的权威状态；动作请求
    // 后端修改该状态。文本草稿使用独立的编辑策略。
    state.toggle_ = item.value("on", false);
    const std::string label_text = text(item, "label");
    const std::string subtitle = text(item, "sub");
    const float touch = context.theme_.metric("touch_height");
    ImGui::PushFont(nullptr, context.theme_.metric("font_size_aux"));
    const float subtitle_height_px = subtitle.empty() ? 0.f : ImGui::GetTextLineHeight() + 4.f;
    ImGui::PopFont();
    const float row_height_px = std::max(touch, 40.f) + subtitle_height_px;
    const float available_width_px = std::max(touch, ImGui::GetContentRegionAvail().x);
    if (ImGui::InvisibleButton("##toggle", ImVec2(available_width_px, row_height_px))) {
        state.toggle_ = !state.toggle_;
        context.emit(item, {{"id", text(item, "id", key)}, {"value", state.toggle_}});
    }
    const auto minimum = ImGui::GetItemRectMin(), maximum = ImGui::GetItemRectMax();
    auto* draw = ImGui::GetWindowDrawList();
    const float track_height_px = touch * 0.5f, track_width_px = track_height_px * 1.73f;
    const float track_x_px = maximum.x - track_width_px;
    const float track_y_px = (minimum.y + maximum.y - track_height_px) * 0.5f;
    draw->AddRectFilled(ImVec2(track_x_px, track_y_px),
                        ImVec2(track_x_px + track_width_px, track_y_px + track_height_px),
                        ImGui::GetColorU32(context.theme_.color(state.toggle_ ? "accent" : "border2")),
                        track_height_px * 0.5f);
    const float knob_radius_px = track_height_px * 0.5f - 3.f;
    const float knob_x_px =
        state.toggle_ ? (track_x_px + track_width_px - knob_radius_px - 3.f) : (track_x_px + knob_radius_px + 3.f);
    draw->AddCircleFilled(ImVec2(knob_x_px, track_y_px + track_height_px * 0.5f),
                          knob_radius_px,
                          ImGui::GetColorU32(context.theme_.color("switch_knob")),
                          18);
    const auto label_size = ImGui::CalcTextSize(label_text.c_str());
    if (subtitle.empty()) {
        draw->AddText(ImVec2(minimum.x, minimum.y + (row_height_px - label_size.y) * 0.5f),
                      ImGui::GetColorU32(context.theme_.color("ink")),
                      label_text.c_str());
    } else {
        const float block_height_px = label_size.y + subtitle_height_px;
        const float top = minimum.y + (row_height_px - block_height_px) * 0.5f;
        draw->AddText(ImVec2(minimum.x, top), ImGui::GetColorU32(context.theme_.color("ink")), label_text.c_str());
        ImGui::PushFont(nullptr, context.theme_.metric("font_size_aux"));
        draw->AddText(ImVec2(minimum.x, top + label_size.y + 2.f),
                      ImGui::GetColorU32(context.theme_.color("muted")),
                      subtitle.c_str());
        ImGui::PopFont();
    }
}
void UiSchemaRenderer::draw_progress(BlockContext& context) {

    const auto percent = std::clamp(context.node_.value("percent", 0.0), 0.0, 100.0);
    ColorScope fill(ImGuiCol_PlotHistogram,
                    context.theme_.color(text(context.node_, "tone") == "ok" ? "ok" : "accent"));
    ImGui::ProgressBar(static_cast<float>(percent / 100), ImVec2(-1, context.theme_.metric("progress_height")), "");
}
void UiSchemaRenderer::draw_badges(BlockContext& context) {

    const auto chip = [&](const Json& item) {
        const auto tone = text(item, "tone");
        ColorScope text_color(ImGuiCol_Text,
                              context.theme_.color(tone == "accent" ? "accent_deep"
                                                   : tone == "ok"   ? "ok"
                                                   : tone == "warn" ? "warn_ink"
                                                                    : "ink2"));
        ColorScope background(ImGuiCol_Button,
                              context.theme_.color(tone == "accent" ? "accent_tint"
                                                   : tone == "warn" ? "warn_bg"
                                                                    : "btn_bg"));
        ImGui::BeginDisabled();
        ImGui::Button(text(item, "text").c_str());
        ImGui::EndDisabled();
    };
    if (context.type_ == "badge")
        chip(context.node_);
    else {
        int index = 0;
        for (const auto& item : array_at(context.node_, "items")) {
            const auto width =
                ImGui::CalcTextSize(text(item, "text").c_str()).x + 2 * context.theme_.metric("frame_padding_x");
            if (index && ImGui::GetContentRegionAvail().x > width + context.theme_.metric("item_spacing_x"))
                ImGui::SameLine();
            IdScope item_id(index++);
            chip(item);
        }
    }
}
void UiSchemaRenderer::draw_row_header(BlockContext& context) {

    label(text(context.node_, "label"));
    ImGui::SameLine();
    if (button(text(context.node_, "button", "OK"), context.theme_))
        context.emit(context.node_);
}
void UiSchemaRenderer::draw_form(BlockContext& context) {

    Card card(context.theme_);
    if (!card.open)
        return;
    Json values = Json::object();
    bool complete_form = true;
    if (context.type_ == "composer") {
        label(text(context.node_, "label"));
        auto* input_state = input(context.scope_, context.path_, context.node_.value("value", Json("")));
        if (!input_state)
            return;
        auto& state = *input_state;
        edit(context.theme_,
             state.buffer_,
             text(context.node_, "placeholder"),
             false,
             true,
             context.theme_.metric("touch_height") * 2);
        state.editing_ = ImGui::IsItemActive();
        values = {{"text", std::string(state.buffer_.data())}};
    } else {
        std::size_t index = 0;
        for (const auto& field : array_at(context.node_, "fields")) {
            const auto key = text(field, "id", text(field, "key", std::to_string(index++)));
            IdScope field_id(key.c_str());
            muted(context.theme_, text(field, "label"));
            auto* input_state = input(context.scope_, context.path_ + "/field/" + key, field.value("value", Json("")));
            if (!input_state) {
                complete_form = false;
                continue;
            }
            auto& state = *input_state;
            edit(context.theme_, state.buffer_, text(field, "placeholder"), field.value("secret", false), false, 0);
            state.editing_ = ImGui::IsItemActive();
            values[key] = std::string(state.buffer_.data());
        }
    }
    bool submitted;
    {
        ImGui::BeginDisabled(!complete_form);
        EndScope disabled{EndScope::Disabled};
        submitted = button(text(context.node_, "button", "Apply"), context.theme_, true);
    }
    if (submitted) {
        context.emit(context.node_, std::move(values));
        if (context.type_ == "kv_form") {
            std::size_t index = 0;
            for (const auto& field : array_at(context.node_, "fields")) {
                const auto key = text(field, "id", text(field, "key", std::to_string(index++)));
                if (field.value("secret", false)) {
                    auto& state = inputs_[context.scope_][context.path_ + "/field/" + key];
                    std::fill(state.buffer_.begin(), state.buffer_.end(), '\0');
                    state.editing_ = false;
                }
            }
        }
    }
}
void UiSchemaRenderer::draw_slider(BlockContext& context) {

    const auto minimum = context.node_.value("min", 0.0), maximum = context.node_.value("max", 1.0);
    auto value = context.node_.value("value", minimum);
    if (std::isfinite(minimum) && std::isfinite(maximum) && std::isfinite(value) && minimum < maximum) {
        const auto label_text = text(context.node_, "label");
        if (!label_text.empty())
            muted(context.theme_, label_text);
        ImGui::SetNextItemWidth(-1);
        // 手指无法点中 6px 拖动柄，因此轨道高度至少为 touch_height。
        ImGui::PushStyleVar(
            ImGuiStyleVar_FramePadding,
            ImVec2(context.theme_.metric("frame_padding_x"),
                   std::max(context.theme_.metric("frame_padding_y"),
                            (context.theme_.metric("touch_height") - ImGui::GetTextLineHeight()) * 0.5f)));
        const bool changed = ImGui::SliderScalar("##slider", ImGuiDataType_Double, &value, &minimum, &maximum, "%.2f");
        ImGui::PopStyleVar();
        // 值改变时排队，待渲染作用域退出后统一派发。
        if (changed)
            context.emit(context.node_, {{"value", value}});
    }
}
void UiSchemaRenderer::draw_input(BlockContext& context) {

    label(text(context.node_, "label"));
    auto* input_state = input(context.scope_, context.path_, context.node_.value("value", Json("")));
    if (!input_state)
        return;
    auto& state = *input_state;
    const bool committed = edit(context.theme_,
                                state.buffer_,
                                text(context.node_, "placeholder"),
                                context.node_.value("secret", false),
                                false,
                                0,
                                true);
    state.editing_ = ImGui::IsItemActive();
    if (committed || ImGui::IsItemDeactivatedAfterEdit())
        context.emit(context.node_, {{"value", std::string(state.buffer_.data())}});
}
void UiSchemaRenderer::draw_feed_card(BlockContext& context) {

    Card card(context.theme_);
    if (!card.open)
        return;
    label(text(context.node_, "author"));
    ImGui::SameLine();
    muted(context.theme_, text(context.node_, "tag"));
    wrapped(text(context.node_, "text"));
    muted(context.theme_, text(context.node_, "meta"));
}
void UiSchemaRenderer::draw_grid(BlockContext& context) {

    const int columns = context.node_.value("columns", 2);
    if (ImGui::BeginTable("##grid", columns, ImGuiTableFlags_SizingStretchSame)) {
        EndScope table{EndScope::Table};
        std::size_t index = 0;
        for (const auto& item : array_at(context.node_, "items")) {
            ImGui::TableNextColumn();
            const auto key = context.path_ + "/" + text(item, "id", std::to_string(index++));
            IdScope item_id(key.c_str());
            if (context.type_ == "grid")
                block(context.scope_, key, item, context.theme_, context.pending_, context.depth_ + 1);
            else {
                Card card(context.theme_);
                if (!card.open)
                    continue;
                if (context.type_ == "switch_grid")
                    draw_toggle(context, item, key);
                else {
                    muted(context.theme_, text(item, "label"));
                    label(text(item, "value"));
                    muted(context.theme_, text(item, "sub"));
                }
            }
        }
    }
}
void UiSchemaRenderer::draw_switches(BlockContext& context) {

    Card card(context.theme_);
    if (!card.open)
        return;
    if (context.type_ == "switch")
        draw_toggle(context, context.node_, context.path_);
    else {
        std::size_t i = 0;
        for (const auto& item : array_at(context.node_, "items")) {
            const auto key = context.path_ + "/" + text(item, "id", std::to_string(i++));
            IdScope item_id(key.c_str());
            draw_toggle(context, item, key);
        }
    }
}
void UiSchemaRenderer::draw_metric(BlockContext& context) {

    Card card(context.theme_);
    if (!card.open)
        return;
    label(text(context.node_, "title", text(context.node_, "label")));
    muted(context.theme_, text(context.node_, "badge"));
    wrapped(text(context.node_, "valueText", text(context.node_, "value_text")));
    draw_progress(context);
    std::size_t i = 0;
    for (const auto& action : array_at(context.node_, "actions")) {
        IdScope action_id(static_cast<int>(i++));
        if (button(text(action, "label"), context.theme_))
            context.emit(action);
    }
}
void UiSchemaRenderer::draw_tabs(BlockContext& context) {

    if (ImGui::BeginTabBar("##tabs")) {
        EndScope bar{EndScope::TabBar};
        std::size_t i = 0;
        for (const auto& tab : array_at(context.node_, "tabs")) {
            const auto key = context.path_ + "/tab/" + text(tab, "id", std::to_string(i++));
            IdScope tab_id(key.c_str());
            if (ImGui::BeginTabItem(text(tab, "label").c_str())) {
                EndScope item{EndScope::TabItem};
                blocks(
                    context.scope_, key, array_at(tab, "blocks"), context.theme_, context.pending_, context.depth_ + 1);
            }
        }
    }
}
void UiSchemaRenderer::draw_container(BlockContext& context) {

    Card card(context.theme_);
    if (!card.open)
        return;
    if (context.node_.contains("title"))
        label(text(context.node_, "title"));
    blocks(context.scope_,
           context.path_,
           array_at(context.node_, context.type_ == "card" ? "blocks" : "items"),
           context.theme_,
           context.pending_,
           context.depth_ + 1);
}
void UiSchemaRenderer::block(const std::string& scope,
                             const std::string& path,
                             const Json& node,
                             const UiTheme& theme,
                             std::vector<Pending>& pending,
                             unsigned depth) {
    if (depth > 32)
        return;
    IdScope id(path.c_str());
    const auto type = text(node, "type", "text");
    BlockContext context{scope, path, node, theme, pending, depth, type};

    if (type == "text")
        wrapped(text(node, "text"));
    else if (type == "section")
        muted(theme, text(node, "text", text(node, "label")));
    else if (type == "button") {
        if (button(text(node, "label", text(node, "button", "OK")), theme, node.value("primary", false)))
            context.emit(node);
    } else if (type == "badge" || type == "tags") {
        draw_badges(context);
    } else if (type == "row_header") {
        draw_row_header(context);
    } else if (type == "composer" || type == "kv_form") {
        draw_form(context);
    } else if (type == "slider") {
        draw_slider(context);
    } else if (type == "input") {
        draw_input(context);
    } else if (type == "feed_card") {
        draw_feed_card(context);
    } else if (type == "metrics_grid" || type == "switch_grid" || type == "grid") {
        draw_grid(context);
    } else if (type == "switch_list" || type == "switch") {
        draw_switches(context);
    } else if (type == "progress_card" || type == "metric_bar") {
        draw_metric(context);
    } else if (type == "tabs") {
        draw_tabs(context);
    } else if (type == "card" || type == "list") {
        draw_container(context);
    }
}
} // namespace agentluo::ui_shell
