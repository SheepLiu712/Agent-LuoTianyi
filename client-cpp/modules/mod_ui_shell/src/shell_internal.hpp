#pragma once
#include <agentluo/contracts/json.hpp>
#include <agentluo/contracts/system.hpp>
#include <agentluo/contracts/ui_layout.hpp>
#include <agentluo/contracts/ui_plugin.hpp>
#include <agentluo/kernel/kernel_events.hpp>
#include <agentluo/kernel/logger.hpp>
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <fstream>
#include <map>
#include <mutex>
#include <optional>
#include <set>
#include <stdexcept>
#include <string>
#include <thread>
#include <ui_shell/draw_components.hpp>
#include <ui_shell/layout_store.hpp>
#include <ui_shell/memory_budget.hpp>
#include <ui_shell/schema_renderer.hpp>
#include <ui_shell/shell_core.hpp>
#include <ui_shell/ui_icons.hpp>
#include <utility>
#include <vector>

namespace agentluo::ui_shell {
constexpr auto kShellWindowFlags = ImGuiWindowFlags_NoTitleBar | ImGuiWindowFlags_NoMove | ImGuiWindowFlags_NoResize |
                                   ImGuiWindowFlags_NoSavedSettings | ImGuiWindowFlags_NoCollapse;
struct Entry {
    // 必须先销毁回调和捕获状态，再释放动态库驻留引用。
    ResourceIdentity identity_;
    std::shared_ptr<void> budget_ticket_;
    UiPluginDescriptor descriptor_;
    Json manifest_;
    std::string file_, scope_;
    bool declarative_{}, scanned_{};
    std::recursive_mutex execution_;
    std::atomic<bool> active_{true};
};
template <class Fn> void invoke(const std::shared_ptr<Entry>& entry, Fn&& fn) {
    std::lock_guard lock(entry->execution_);
    if (!entry->active_)
        return;
    ResourceScope resource(entry->identity_);
    try {
        fn(entry->descriptor_);
    } catch (const std::exception& error) {
        log(LogLevel::Error, "ui_shell", entry->descriptor_.plugin_id + ": " + error.what());
    } catch (...) {
        log(LogLevel::Error, "ui_shell", "plugin callback failed");
    }
}
void retire(const std::shared_ptr<Entry>& entry);
struct PluginView {
    std::shared_ptr<Entry> entry;
    UiSlot slot;
    int order;
    bool visible, ready, layout_allowed;
    bool effective() const {
        return entry->active_ && visible && ready && layout_allowed;
    }
};
PluginView view(const std::shared_ptr<Entry>& entry, const Json& document, const ServiceRegistry& services);
std::string resolve_icon_name(const UiPluginDescriptor& plugin_descriptor, const std::string& theme_id);
// 舞台和内容矩形的唯一计算来源。render_frame() 和
// compute_stage_bounds() 均经过此处，确保背景、Live2D 与 UI
// 对舞台位置始终保持一致。
struct LayoutRects {
    UiStageBounds stage;
    float status_x{}, status_y{}, status_width_px{}, status_height_px{};
    bool has_content{};
    float content_x{}, content_y{}, content_width_px{}, content_height_px{};
};
struct RenderContext {
    const UiTheme& theme;
    const std::vector<PluginView>& plugins;
    const std::string& drawer;
    const std::set<std::string>& overlays;
    const UiLayoutConfig& config;
    const PluginView* displayed;
    float width_px, height_px, gap_px;
    bool voice, vertical;
    std::vector<const PluginView*> navigation;
    float rail_width_px{}, drawer_width_px{}, drawer_x_px{};
    ImVec2 dock_pos, dock_size, dock_padding;
    LayoutRects rects;
    float margin_px;
    UiStageBounds stage;
    float hud_y_px, hud_left_px, hud_width_px, hud_area_height_px;

    RenderContext(const UiTheme& theme_value,
                  const std::vector<PluginView>& plugin_views,
                  const std::string& drawer_id,
                  const std::set<std::string>& overlay_ids,
                  const UiLayoutConfig& config_value,
                  const PluginView* displayed_plugin,
                  float viewport_width_px,
                  float viewport_height_px,
                  float drawer_fraction);
};
struct UiShellCore::Impl {
    struct Shared {
        mutable std::mutex mutex_;
        bool running_{true};
        std::map<std::string, std::shared_ptr<Entry>> plugins_;
        std::string drawer_;
        std::set<std::string> overlays_;
        std::vector<std::weak_ptr<Entry>> activations_;
        std::optional<double> lux_;
        UiStageBounds stage_;
        std::uint64_t serial_{};
    };
    ServiceRegistry& services_;
    EventBus& events_;
    RuntimePaths paths_;
    const std::filesystem::path plugin_config_root_;
    ResourceIdentity identity_ = current_resource_identity();
    const std::thread::id owner_ = std::this_thread::get_id();
    ThemeCatalog themes_;
    LayoutStore layout_;
    UiSchemaRenderer renderer_;
    UiByteBudget plugin_budget_{kMaxUiPluginBytes, 2 * kMaxUiPlugins};
    std::shared_ptr<Shared> state_ = std::make_shared<Shared>();
    std::vector<EventBus::Subscription> subscriptions_;
    std::mutex scan_mutex_;
    ImGuiContext* graphics_context_{};
    bool inspect_{}, inspect_layout_{};
    std::string displayed_drawer_;
    std::string modal_name_;
    float drawer_fraction_{};
    double scan_elapsed_{};

    struct HudEntry {
        const PluginView* plugin{};
        bool custom{};
        std::string label;
        std::string icon;
        float pill_w{};
    };
    struct FrameState {
        std::vector<PluginView> plugins;
        std::string drawer;
        std::set<std::string> overlays;
        UiLayoutConfig config;
        const PluginView* displayed{};
        std::optional<RenderContext> context;
    };
    std::optional<FrameState> pending_frame_;
    void publish_stage(const RenderContext& context);
    Impl(ServiceRegistry& service_registry, EventBus& event_bus, RuntimePaths runtime_paths, const std::string& preset);
    void owner_only() const;
    void running() const;
    std::string theme_id() const;
    void dispatch_activations();
    std::optional<FrameState> prepare_frame(const UiTheme& theme, double seconds);
    std::shared_ptr<Entry> require(const std::string& id) const;
    std::vector<PluginView> views(const Json& document) const;
    UiPluginDescriptor declarative_descriptor(const Json& manifest);
    bool load(const Json& manifest,
              const std::string& file,
              bool scanned,
              std::vector<std::shared_ptr<Entry>>* retired = nullptr);
    void content(const PluginView& plugin, const UiTheme& theme, bool inspect_schema = false);
    void draw_stage_widgets(const RenderContext& context);
    void draw_drawer_header(const RenderContext& context, UiShellCore& shell);
    void draw_unsaved_banner(const RenderContext& context, UiShellCore& shell);
    void draw_drawer(const RenderContext& context, UiShellCore& shell);
    void draw_overlays(const RenderContext& context, UiShellCore& shell);
    void draw_modals(const RenderContext& context, UiShellCore& shell);
    void activate_plugin(const PluginView& plugin, UiShellCore& shell);
    void draw_navigation_badge(const RenderContext& context, const std::string& badge, ImVec2 minimum, ImVec2 maximum);
    void draw_navigation_indicator(const RenderContext& context, ImVec2 minimum, ImVec2 maximum, float x);
    void draw_navigation_background(const RenderContext& context,
                                    const UiPluginDescriptor& plugin_descriptor,
                                    bool selected,
                                    bool hovered,
                                    ImVec2 minimum,
                                    ImVec2 maximum);
    void draw_navigation_item(const RenderContext& context,
                              UiShellCore& shell,
                              const PluginView& plugin,
                              float item_width_px,
                              float item_height_px,
                              float x);
    void draw_navigation(const RenderContext& context, UiShellCore& shell);
    std::string hud_text(const PluginView& plugin);
    void draw_voice_status(const RenderContext& context);
    std::vector<HudEntry>
    collect_hud_items(const RenderContext& context, UiSlot slot, float pill_height_px, float icon_size_px);
    void draw_hud_pill(const RenderContext& context, const HudEntry& item, float pill_height_px, float icon_size_px);
    void draw_hud_slot(const RenderContext& context, UiSlot slot);
    void draw_hud(const RenderContext& context);
};
} // namespace agentluo::ui_shell
