#pragma once
#include <agentluo/contracts/kernel_control.hpp>
#include <agentluo/contracts/ui_layout.hpp>
#include <agentluo/contracts/ui_plugin.hpp>
#include <agentluo/contracts/ui_shell.hpp>
#include <agentluo/kernel/module.hpp>
#include <agentluo/kernel/resource_scope.hpp>
#include <chrono>
#include <future>
#include <memory>
#include <mutex>
#include <stdexcept>
namespace {
using namespace agentluo;
struct PanelState {
    std::recursive_mutex mutex;
    bool alive{true}, maintenance{};
    std::string error;
    Json exported;
    Json modules = Json::array();
    std::weak_ptr<IUiShellService> shell;
    ServiceRegistry* services{};
    ResourceIdentity identity;
};
class Observer final : public IKernelControlObserver {
    std::weak_ptr<PanelState> state_;
    ResourceIdentity identity_;

  public:
    explicit Observer(const std::shared_ptr<PanelState>& state) : state_(state), identity_(state->identity) {
    }
    bool started() override {
        const auto state = state_.lock();
        if (!state)
            return false;
        std::lock_guard lock(state->mutex);
        return state->alive;
    }
    void completed(KernelControlResult result) override {
        if (const auto state = state_.lock()) {
            std::lock_guard lock(state->mutex);
            if (state->alive)
                state->error = result.ok() ? "" : result.detail;
        }
    }
};
void layout_action(PanelState& state, IUiShellService& shell, const std::string& action, const Json& payload) {
    const auto id = [&] {
        return payload.at("plugin_id").get<std::string>();
    };
    if (action == "ui.set_visible")
        shell.set_plugin_visible(id(), payload.at("value").get<bool>());
    else if (action == "ui.set_order")
        shell.set_plugin_order(id(), payload.at("order").get<int>());
    else if (action == "ui.set_slot")
        shell.set_plugin_slot(id(), payload.at("slot").get<UiSlot>());
    else if (action == "ui.apply_preset")
        shell.apply_layout_preset(payload.at("preset").get<std::string>());
    else if (action == "ui.save_layout")
        shell.save_layout_config();
    else if (action == "ui.export_layout")
        state.exported = shell.export_layout_config();
    else {
        auto config = shell.export_layout_config().at("layout").get<UiLayoutConfig>();
        const auto patch = action == "settings.layout_field"
                               ? Json{{payload.at("key").get<std::string>(), payload.at("value")}}
                               : payload.at("layout");
        patch.get_to(config);
        shell.apply_layout_config({{"layout", Json(config)}});
    }
}
void control_action(const std::shared_ptr<PanelState>& state, const std::string& action, const Json& payload) {
    const auto control = state->services->find<IKernelControlService>();
    if (!control) {
        state->error = "host control unavailable";
        return;
    }
    KernelControlAction operation;
    KernelModuleRequest request;
    std::string old_id;
    if (action == "gui.unload") {
        operation = KernelControlAction::UnloadUi;
    } else if (action == "module.swap_sync") {
        for (const auto& item : state->modules)
            if (item.at("id") == "sync_memory" || item.at("id") == "sync_sqlite")
                old_id = item.at("id").get<std::string>();
        if (old_id.empty())
            throw std::runtime_error("module is not loaded");
        request.id = old_id == "sync_memory" ? "sync_sqlite" : "sync_memory";
        operation = KernelControlAction::SwapProvider;
    } else {
        request.id = payload.at("id").get<std::string>();
        if (request.id == "debug_panel")
            throw std::runtime_error("operation is not permitted");
        if (action == "module.load")
            operation = KernelControlAction::Load;
        else if (action == "module.unload")
            operation = KernelControlAction::Unload;
        else if (action == "module.reload")
            operation = KernelControlAction::Reload;
        else
            throw std::invalid_argument("invalid module request");
        if (payload.contains("path"))
            request.path = payload.at("path").get<std::string>();
        if (payload.contains("config"))
            request.config = payload.at("config");
    }
    control->submit_observed(operation, std::move(request), std::make_shared<Observer>(state), std::move(old_id));
}
inline void panel_action(const std::weak_ptr<PanelState>& weak, const std::string& action, const Json& payload) {
    const auto state = weak.lock();
    if (!state)
        return;
    std::lock_guard lock(state->mutex);
    const auto shell = state->shell.lock();
    if (!state->alive || !shell)
        return;
    ResourceScope scope(state->identity);
    try {
        if (!payload.is_object())
            throw std::invalid_argument("invalid module request");
        if (action == "ui.maint") {
            state->maintenance = payload.at("value").get<bool>();
            return;
        }
        if (!state->maintenance)
            return;
        if (action.starts_with("module.") || action == "gui.unload")
            control_action(state, action, payload);
        else
            layout_action(*state, *shell, action, payload);
    } catch (...) {
        state->error = "invalid module request";
    }
}
}
