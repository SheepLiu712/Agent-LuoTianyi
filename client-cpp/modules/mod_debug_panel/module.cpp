#include "maintenance_controller.hpp"
#include "panel_schema.hpp"
#include <agentluo/contracts/abi.hpp>
#include <agentluo/support/module_config.hpp>
namespace {
using namespace agentluo;
class DebugPanelModule final : public IModule {
    ModuleContext* context_{};
    std::shared_ptr<PanelState> state_;
    std::future<KernelControlResult> metadata_;

  public:
    ModuleManifest manifest() const override {
        ModuleManifest manifest{"debug_panel"};
        manifest.requires_mods = {"ui_shell"};
        manifest.needs_main_thread_tick = true;
        manifest.service_dependencies = {{IUiShellService::kServiceId, 1, true},
                                         {IKernelControlService::kServiceId, 1, false}};
        return manifest;
    }
    void init(ModuleContext& context) override {
        if (!agentluo::module_config(context).is_object())
            throw std::invalid_argument("debug panel config must be an object");
        context_ = &context;
    }
    void start() override {
        auto shell = context_->services().find<IUiShellService>();
        if (!shell)
            throw std::runtime_error("UI shell unavailable");
        state_ = std::make_shared<PanelState>();
        state_->shell = shell;
        state_->services = &context_->services();
        state_->identity = current_resource_identity();
        if (!context_->services().find<IKernelControlService>())
            state_->error = "host control unavailable";
        const std::weak_ptr<PanelState> weak = state_;
        UiPluginDescriptor plugin;
        plugin.plugin_id = "builtin.kernel_mgr";
        plugin.title = "内核与布局";
        plugin.icon = "plugins";
        plugin.source = "debug_panel";
        plugin.slot = UiSlot::DockDrawer;
        plugin.order = 90;
        plugin.default_visible = false;
        plugin.schema_provider = [weak] {
            const auto state = weak.lock();
            if (!state)
                return Json::object();
            std::lock_guard lock(state->mutex);
            const auto shell = state->shell.lock();
            if (!state->alive || !shell)
                return Json::object();
            return panel_schema(*shell, state->maintenance, state->modules, state->exported, state->error);
        };
        plugin.on_action = [weak](const auto& action, const Json& payload) {
            panel_action(weak, action, payload);
        };
        shell->register_plugin(std::move(plugin));
    }
    void tick(double) override {
        if (!state_)
            return;
        std::lock_guard lock(state_->mutex);
        ResourceScope scope(state_->identity);
        if (metadata_.valid()) {
            if (metadata_.wait_for(std::chrono::milliseconds{0}) != std::future_status::ready)
                return;
            const auto result = metadata_.get();
            if (result.ok()) {
                state_->modules = Json::array();
                for (const auto& module : result.modules)
                    state_->modules.push_back({{"id", module.id},
                                               {"state", module.state},
                                               {"path", module.path},
                                               {"render_host", module.render_host}});
            } else
                state_->error = result.detail;
        }
        if (const auto control = context_->services().find<IKernelControlService>())
            metadata_ = control->list();
    }
    void stop() override {
        if (!state_)
            return;
        {
            std::lock_guard lock(state_->mutex);
            state_->alive = false;
            state_->maintenance = false;
        }
        if (const auto shell = state_->shell.lock())
            shell->unregister_plugin("builtin.kernel_mgr");
        metadata_ = {};
        state_.reset();
    }
    void shutdown() override {
        stop();
        context_ = nullptr;
    }
};
}
#if AGENTLUO_DYNAMIC_MODULES
AGENTLUO_EXPORT_CONTRACT_MODULE(DebugPanelModule)
#else
extern "C" agentluo::IModule* agentluo_create_debug_panel() {
    return new DebugPanelModule;
}
#endif
