#include "shell_internal.hpp"
#include <agentluo/contracts/display.hpp>
namespace agentluo::ui_shell {
using namespace detail;
void compute_voice_layout(LayoutRects& rects,
                          const UiTheme& theme,
                          float width_px,
                          float height_px,
                          float margin,
                          float min_stage_ratio,
                          float max_content) {

    // 内容停靠短边，舞台保留其余空间，因此舞台高度
    // 始终不低于屏幕高度的 min_stage 比例。
    const float status_height_px =
        std::min(theme.metric("status_line_height"), height_px * theme.metric("status_max_ratio"));
    rects.status_x = margin;
    rects.status_y = margin;
    rects.status_width_px = std::max(1.f, width_px - 2 * margin);
    rects.status_height_px = status_height_px;
    const float top = margin + status_height_px + margin;
    const float body_height_px = std::max(1.f, height_px - top - margin);
    const float body_width_px = std::max(1.f, width_px - 2 * margin);
    if (width_px >= height_px) {
        const float content_width_px =
            std::max(1.f, std::min(body_width_px * max_content, body_width_px - margin - width_px * min_stage_ratio));
        rects.stage.x = margin;
        rects.stage.y = top;
        rects.stage.width = std::max(1.f, body_width_px - content_width_px - margin);
        rects.stage.height = body_height_px;
        rects.has_content = true;
        rects.content_x = width_px - margin - content_width_px;
        rects.content_y = top;
        rects.content_width_px = content_width_px;
        rects.content_height_px = body_height_px;
    } else {
        // 内容占比受配置限制，并尽量避免将舞台高度
        // 压缩到低于全屏高度的 min_stage 比例。
        const float content_height_px = std::max(
            1.f, std::min(body_height_px * max_content, body_height_px - margin - height_px * min_stage_ratio));
        rects.stage.x = margin;
        rects.stage.y = top;
        rects.stage.width = body_width_px;
        rects.stage.height = std::max(1.f, body_height_px - content_height_px - margin);
        rects.has_content = true;
        rects.content_x = margin;
        rects.content_y = height_px - margin - content_height_px;
        rects.content_width_px = body_width_px;
        rects.content_height_px = content_height_px;
    }
}
RenderContext::RenderContext(const UiTheme& theme_value,
                             const std::vector<PluginView>& plugin_views,
                             const std::string& drawer_id,
                             const std::set<std::string>& overlay_ids,
                             const UiLayoutConfig& config_value,
                             const PluginView* displayed_plugin,
                             float viewport_width_px,
                             float viewport_height_px,
                             float drawer_fraction)
    : theme(theme_value), plugins(plugin_views), drawer(drawer_id), overlays(overlay_ids), config(config_value),
      displayed(displayed_plugin), width_px(viewport_width_px), height_px(viewport_height_px) {
    gap_px = theme.metric("item_spacing_x");
    voice = config.layout_mode == "voice";
    const bool show_nav = !voice && config.navigation == "dock";
    vertical = config.dock_position == "left" || config.dock_position == "right";
    if (show_nav)
        for (const auto& plugin : plugins)
            if (plugin.effective() && (plugin.slot == UiSlot::DockDrawer || plugin.slot == UiSlot::DockOverlay))
                navigation.push_back(&plugin);

    margin_px = std::min(theme.metric("margin"), std::min(width_px, height_px) * theme.metric("margin_max_ratio"));
    rail_width_px = std::min(theme.metric("rail_width"), width_px * theme.metric("rail_max_ratio"));
    const bool dock = !navigation.empty();
    const float left = dock && config.dock_position == "left" ? rail_width_px : 0;
    const float right = dock && config.dock_position == "right" ? rail_width_px : 0;
    const float base = std::max(1.f, width_px - left - right - 2 * margin_px);
    const float hud = std::min(theme.metric("hud_height"), height_px * theme.metric("hud_max_ratio"));
    const bool top = config.dock_position == "top";
    if (dock) {
        const float item_width = theme.metric("dock_item_width");
        const float item_height = std::max(theme.metric("touch_height"), theme.metric("dock_item_height"));
        dock_padding.x = vertical ? std::max(theme.metric("rail_padding_min"), (rail_width_px - item_width) * 0.5f)
                                  : theme.metric("dock_padding_x");
        dock_padding.y = theme.metric(vertical ? "rail_padding_y" : "dock_padding_y");
        const float desired =
            navigation.size() * item_width + (navigation.size() - 1) * theme.metric("touch_gap") + 2 * dock_padding.x;
        dock_size = {vertical ? rail_width_px : std::min(base, desired),
                     vertical ? height_px : std::min(height_px, item_height + 2 * dock_padding.y)};
        dock_pos.x = vertical ? (left > 0 ? 0 : width_px - rail_width_px) : (width_px - dock_size.x) * 0.5f;
        dock_pos.y = vertical ? 0
                     : top    ? margin_px + hud + theme.metric("inner_spacing_y")
                              : height_px - margin_px - dock_size.y;
    }
    drawer_width_px = std::min(base, static_cast<float>(width_px * config.drawer_width_ratio));
    const float reserve = displayed && !voice ? (drawer_width_px + margin_px) * drawer_fraction : 0;
    const bool from_left = config.drawer_side == "left";
    if (voice) {
        compute_voice_layout(rects,
                             theme,
                             width_px,
                             height_px,
                             margin_px,
                             theme.metric("stage_min_ratio"),
                             static_cast<float>(config.voice_content_max_ratio));
        stage = rects.stage;
    } else {
        stage.x = left + margin_px + (config.drawer_dodge_stage && from_left ? reserve : 0);
        stage.y = dock && top ? dock_pos.y + dock_size.y + margin_px : margin_px;
        const float bottom = dock && config.dock_position == "bottom" ? dock_pos.y : height_px;
        stage.width = std::max(1.f, base - (config.drawer_dodge_stage ? reserve : 0));
        stage.height = std::max(1.f, bottom - stage.y - margin_px);
        const float inset = theme.metric("hud_inset_x");
        hud_y_px = top && dock ? margin_px : stage.y + theme.metric("hud_inset_y");
        hud_left_px = top && dock ? left + margin_px + (from_left ? reserve : 0) : stage.x + inset;
        hud_width_px = std::max(1.f, top && dock ? base - reserve : stage.width - 2 * inset);
        hud_area_height_px = hud;
    }
    stage.scale = static_cast<float>(config.stage_scale);
    stage.offset_x = static_cast<float>(config.stage_offset_x);
    stage.offset_y = static_cast<float>(config.stage_offset_y);
    const float slide = (1 - drawer_fraction) * (drawer_width_px + margin_px);
    drawer_x_px = from_left ? left + margin_px - slide : width_px - right - margin_px - drawer_width_px + slide;
}
void UiShellCore::Impl::publish_stage(const RenderContext& context) {
    const auto& stage = context.stage;
    {
        std::lock_guard lock(state_->mutex_);
        state_->stage_ = stage;
    }
    events_.publish(StageBoundsEvent{stage.x,
                                     stage.y,
                                     stage.width,
                                     stage.height,
                                     static_cast<int>(context.width_px),
                                     static_cast<int>(context.height_px),
                                     stage.scale,
                                     stage.offset_x,
                                     stage.offset_y,
                                     context.config.layout_mode});
}
UiStageBounds UiShellCore::stage_bounds() const {
    const auto& implementation = *impl_;
    std::lock_guard lock(implementation.state_->mutex_);
    return implementation.state_->stage_;
}
UiStageBounds UiShellCore::compute_stage_bounds(int width, int height) const {
    const auto& implementation = *impl_;
    const auto& theme = implementation.themes_.get(current_theme());
    std::lock_guard lock(implementation.state_->mutex_);
    const auto config = implementation.layout_.layout();
    const auto plugins = implementation.views(implementation.layout_.snapshot());
    return RenderContext(theme, plugins, {}, {}, config, nullptr, std::max(width, 1), std::max(height, 1), 0).stage;
}
} // namespace agentluo::ui_shell
