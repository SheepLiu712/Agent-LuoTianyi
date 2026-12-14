#include "shell_internal.hpp"
namespace agentluo::ui_shell {
using namespace detail;
struct FrameStyleRestore {
    ImGuiStyle previous_ = ImGui::GetStyle();
    bool font_pushed_{};
    ~FrameStyleRestore() {
        if (font_pushed_)
            ImGui::PopFont();
        ImGui::GetStyle() = previous_;
    }
};

UiShellCore::Impl::Impl(ServiceRegistry& service_registry,
                        EventBus& event_bus,
                        RuntimePaths runtime_paths,
                        const std::string& preset)
    : services_(service_registry), events_(event_bus), paths_(std::move(runtime_paths)),
      plugin_config_root_(ui_config_path(paths_, "ui_plugins")), themes_(ui_config_path(paths_, "ui_themes.json")),
      layout_(paths_, preset) {
    if (identity_.owner.empty())
        throw std::invalid_argument("UI shell construction requires an owner ResourceScope");
    if (!themes_.contains(layout_.snapshot().at("theme").get<std::string>()))
        layout_.apply({{"theme", "light_tianyi"}});
    const std::weak_ptr<Shared> weak = state_;
    subscriptions_.push_back(events_.subscribe<SensorEvent>([weak](const SensorEvent& event) {
        if (event.kind != "light" && event.kind != "illuminance" && event.kind != "ambient_light")
            return;
        const auto& payload = event.payload;
        if (!payload.is_object() || !payload.contains("lux") || !payload["lux"].is_number())
            return;
        const auto lux = payload["lux"].get<double>();
        if (!std::isfinite(lux) || lux < 0)
            return;
        if (auto shared = weak.lock()) {
            std::lock_guard lock(shared->mutex_);
            if (shared->running_)
                shared->lux_ = lux;
        }
    }));
    subscriptions_.push_back(events_.subscribe<ModuleLifecycleEvent>([weak](const ModuleLifecycleEvent& event) {
        if (event.state != "stopped")
            return;
        auto shared = weak.lock();
        if (!shared)
            return;
        std::vector<std::shared_ptr<Entry>> removed;
        {
            std::lock_guard lock(shared->mutex_);
            for (auto iterator = shared->plugins_.begin(); iterator != shared->plugins_.end();) {
                if (iterator->second->identity_.owner == event.module_id) {
                    iterator->second->active_ = false;
                    if (shared->drawer_ == iterator->first)
                        shared->drawer_.clear();
                    shared->overlays_.erase(iterator->first);
                    removed.push_back(iterator->second);
                    iterator = shared->plugins_.erase(iterator);
                } else
                    ++iterator;
            }
        }
        for (const auto& entry : removed)
            retire(entry);
    }));
}
void UiShellCore::Impl::owner_only() const {
    if (std::this_thread::get_id() != owner_)
        throw std::logic_error("UI shell graphics require owner thread");
}
void UiShellCore::Impl::running() const {
    if (!state_->running_)
        throw std::runtime_error("UI shell stopped");
}
std::string UiShellCore::Impl::theme_id() const {
    auto config = layout_.layout();
    if (config.auto_theme_from_light_sensor && state_->lux_)
        return *state_->lux_ < config.light_sensor_dark_threshold_lux ? "dark_moonlight" : "light_tianyi";
    return layout_.snapshot().at("theme").get<std::string>();
}
void UiShellCore::Impl::dispatch_activations() {
    std::vector<std::weak_ptr<Entry>> activations;
    {
        std::lock_guard lock(state_->mutex_);
        activations.swap(state_->activations_);
    }
    for (const auto& weak : activations)
        if (auto entry = weak.lock()) {
            bool eligible;
            {
                std::lock_guard lock(state_->mutex_);
                eligible = state_->running_ && view(entry, layout_.snapshot(), services_).effective();
            }
            if (eligible)
                invoke(entry, [](const UiPluginDescriptor& plugin_descriptor) {
                    if (plugin_descriptor.on_activate)
                        plugin_descriptor.on_activate();
                });
        }
}
std::optional<UiShellCore::Impl::FrameState> UiShellCore::Impl::prepare_frame(const UiTheme& theme, double seconds) {
    FrameState frame;
    auto& plugins = frame.plugins;
    auto& drawer = frame.drawer;
    auto& overlays = frame.overlays;
    auto& layout = frame.config;
    {
        std::lock_guard lock(state_->mutex_);
        if (!state_->running_)
            return std::nullopt;
        layout = layout_.layout();
        plugins = views(layout_.snapshot());
        drawer = state_->drawer_;
        overlays = state_->overlays_;
    }
    const auto find = [&](const std::string& id) -> const PluginView* {
        for (const auto& plugin : plugins)
            if (plugin.entry->descriptor_.plugin_id == id && plugin.effective())
                return &plugin;
        return nullptr;
    };
    const auto* active = find(drawer);
    if (!active || active->slot != UiSlot::DockDrawer) {
        std::lock_guard lock(state_->mutex_);
        if (state_->drawer_ == drawer)
            state_->drawer_.clear();
        drawer.clear();
        active = nullptr;
    }
    if (active && displayed_drawer_ != drawer) {
        displayed_drawer_ = drawer;
        inspect_ = false;
        inspect_layout_ = false;
    }
    const auto slide_seconds = theme.metric("drawer_slide_seconds");
    const float interpolation =
        slide_seconds <= 0 ? 1.f : static_cast<float>(1 - std::exp(-seconds * 6 / slide_seconds));
    drawer_fraction_ += ((active ? 1.f : 0.f) - drawer_fraction_) * interpolation;
    if (drawer_fraction_ < 0.001f) {
        drawer_fraction_ = 0;
        if (!active)
            displayed_drawer_.clear();
    }
    const auto* displayed = find(displayed_drawer_);
    if (displayed && displayed->slot != UiSlot::DockDrawer)
        displayed = nullptr;
    if (!displayed)
        drawer_fraction_ = 0;
    std::set<std::string> scopes;
    for (const auto& plugin : plugins)
        scopes.insert(plugin.entry->scope_);
    renderer_.retain_scopes(scopes);

    frame.displayed = displayed;
    return frame;
}
UiShellCore::UiShellCore(ServiceRegistry& services, EventBus& events, RuntimePaths paths, const std::string& preset)
    : impl_(std::make_unique<Impl>(services, events, std::move(paths), preset)) {
    scan_declarative_plugins();
}
UiShellCore::~UiShellCore() {
    shutdown();
}
void UiShellCore::apply_layout_config(const Json& patch) {
    auto& implementation = *impl_;
    std::lock_guard lock(implementation.state_->mutex_);
    implementation.running();
    if (patch.is_object() && patch.contains("theme") &&
        (!patch["theme"].is_string() || !implementation.themes_.contains(patch["theme"].get<std::string>())))
        throw std::invalid_argument("unknown UI theme");
    implementation.layout_.apply(patch);
    if (patch.contains("theme"))
        implementation.state_->lux_.reset();
}
Json UiShellCore::export_layout_config() const {
    const auto& implementation = *impl_;
    std::lock_guard lock(implementation.state_->mutex_);
    auto result = implementation.layout_.snapshot();
    for (const auto& plugin : implementation.views(result)) {
        const auto& plugin_descriptor = plugin.entry->descriptor_;
        result["plugins"][plugin_descriptor.plugin_id] = {
            {"slot", plugin.slot}, {"visible", plugin.visible}, {"order", plugin.order}};
    }
    return result;
}
void UiShellCore::save_layout_config() {
    auto& implementation = *impl_;
    std::lock_guard lock(implementation.state_->mutex_);
    implementation.running();
    implementation.layout_.save();
}
void UiShellCore::apply_layout_preset(const std::string& name) {
    auto& implementation = *impl_;
    std::lock_guard lock(implementation.state_->mutex_);
    implementation.running();
    const auto document = implementation.layout_.snapshot();
    const auto& presets = document.at("presets");
    if (presets.contains(name) && presets[name].contains("theme") &&
        (!presets[name]["theme"].is_string() ||
         !implementation.themes_.contains(presets[name]["theme"].get<std::string>())))
        throw std::invalid_argument("unknown UI theme in preset");
    implementation.layout_.apply_preset(name);
    implementation.state_->drawer_.clear();
    implementation.state_->overlays_.clear();
}
void UiShellCore::set_theme(const std::string& id) {
    apply_layout_config({{"theme", id}});
}
std::string UiShellCore::current_theme() const {
    const auto& implementation = *impl_;
    std::lock_guard lock(implementation.state_->mutex_);
    return implementation.theme_id();
}
void UiShellCore::open_drawer(const std::string& id) {
    auto& implementation = *impl_;
    std::lock_guard lock(implementation.state_->mutex_);
    implementation.running();
    auto entry = implementation.require(id);
    auto plugin = view(entry, implementation.layout_.snapshot(), implementation.services_);
    if (plugin.slot != UiSlot::DockDrawer || !plugin.effective())
        throw std::invalid_argument("UI drawer is not available: " + id);
    if (implementation.state_->drawer_ != id)
        implementation.state_->activations_.push_back(entry);
    implementation.state_->drawer_ = id;
}
void UiShellCore::close_drawer() {
    auto& implementation = *impl_;
    std::lock_guard lock(implementation.state_->mutex_);
    implementation.state_->drawer_.clear();
}
std::string UiShellCore::active_drawer() const {
    const auto& implementation = *impl_;
    std::lock_guard lock(implementation.state_->mutex_);
    auto iterator = implementation.state_->plugins_.find(implementation.state_->drawer_);
    if (iterator == implementation.state_->plugins_.end())
        return {};
    const auto plugin = view(iterator->second, implementation.layout_.snapshot(), implementation.services_);
    return plugin.slot == UiSlot::DockDrawer && plugin.effective() ? iterator->first : std::string{};
}
Json UiShellCore::current_theme_tokens() const {
    return impl_->themes_.get(current_theme()).tokens;
}
bool UiShellCore::layout_dirty() const {
    return impl_->layout_.dirty();
}
void UiShellCore::initialize_graphics() {
    auto& implementation = *impl_;
    implementation.owner_only();
    if (!ImGui::GetCurrentContext())
        throw std::logic_error("UI shell requires ImGui context");
    if (implementation.graphics_context_) {
        if (implementation.graphics_context_ != ImGui::GetCurrentContext())
            throw std::logic_error("UI shell context changed");
        return;
    }
    const auto& theme = implementation.themes_.get(current_theme());
    implementation.themes_.load_system_font(theme);
    theme.apply();
    implementation.graphics_context_ = ImGui::GetCurrentContext();
}
void UiShellCore::begin_layout(int width, int height, double delta_seconds) {
    auto& implementation = *impl_;
    implementation.owner_only();
    {
        std::lock_guard lock(implementation.state_->mutex_);
        if (!implementation.state_->running_)
            return;
    }
    const auto seconds = std::isfinite(delta_seconds) ? std::clamp(delta_seconds, 0.0, 0.25) : 0.0;
    const auto& theme = implementation.themes_.get(current_theme());
    // 即使没有图形上下文，文件热重载和服务可见性仍继续处理。
    implementation.scan_elapsed_ += seconds;
    if (implementation.scan_elapsed_ >= theme.metric("plugin_scan_seconds")) {
        implementation.scan_elapsed_ = 0;
        scan_declarative_plugins();
    }
    implementation.pending_frame_.reset();
    if (width <= 0 || height <= 0)
        return;
    implementation.dispatch_activations();
    auto prepared = implementation.prepare_frame(theme, seconds);
    if (!prepared)
        return;
    implementation.pending_frame_.emplace(std::move(*prepared));
    auto& frame = implementation.pending_frame_;
    frame->context.emplace(theme,
                           frame->plugins,
                           frame->drawer,
                           frame->overlays,
                           frame->config,
                           frame->displayed,
                           width,
                           height,
                           implementation.drawer_fraction_);
    implementation.publish_stage(*frame->context);
}
void UiShellCore::render_frame(int width, int height, double delta_seconds) {
    auto& implementation = *impl_;
    implementation.owner_only();
    auto& frame = implementation.pending_frame_;
    if (!frame || frame->context->width_px != width || frame->context->height_px != height)
        begin_layout(width, height, delta_seconds);
    struct ReleaseFrame {
        std::optional<Impl::FrameState>& frame;
        ~ReleaseFrame() {
            frame.reset();
        }
    } release{frame};
    if (!frame || !ImGui::GetCurrentContext())
        return;
    const auto& context = *frame->context;
    const auto& theme = context.theme;
    if (implementation.graphics_context_ && implementation.graphics_context_ != ImGui::GetCurrentContext())
        throw std::logic_error("UI shell context changed");
    if (!implementation.graphics_context_)
        implementation.graphics_context_ = ImGui::GetCurrentContext();
    FrameStyleRestore restore;
    theme.apply();
    ImGui::PushFont(nullptr, theme.metric("font_size_body"));
    restore.font_pushed_ = true;
    // 淡色扁平舞台边框；实际背景渐变在 Live2D 下方以 z_order = -100 绘制。
    ImGui::GetBackgroundDrawList()->AddRect(
        ImVec2(context.stage.x, context.stage.y),
        ImVec2(context.stage.x + context.stage.width, context.stage.y + context.stage.height),
        ImGui::GetColorU32(context.theme.color("border")),
        context.theme.metric("card_rounding"),
        0,
        context.theme.metric("border_width"));

    implementation.draw_navigation(context, *this);
    implementation.draw_hud(context);
    implementation.draw_stage_widgets(context);
    implementation.draw_drawer(context, *this);
    implementation.draw_overlays(context, *this);
    implementation.draw_modals(context, *this);
}
} // namespace agentluo::ui_shell
