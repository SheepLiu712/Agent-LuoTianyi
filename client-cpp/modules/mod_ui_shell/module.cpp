#include "src/ui_controller.hpp"
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/audio.hpp>
#include <agentluo/contracts/call.hpp>
#include <agentluo/contracts/chat.hpp>
#include <agentluo/contracts/dynamics.hpp>
#include <agentluo/contracts/live2d.hpp>
#include <agentluo/contracts/pairing.hpp>
#include <agentluo/contracts/sync.hpp>
namespace agentluo::ui_shell {
using namespace std::chrono_literals;
void UiShellController::start() {
    owner_only();
    shell_ = std::make_shared<ui_shell::UiShellCore>(services_, events_, paths_, default_layout_preset_);
    auto bridge = make_bridge();
    builtin_ids_ = ui_shell::builtin::register_all(*shell_, bridge);
    connect_host();
    worker_ = std::thread([this] {
        run();
    });
    refresh_status();
}
void UiShellController::stop() {
    if (stopping_.exchange(true))
        return;
    disconnect_host();
    if (shell_) {
        for (const auto& id : builtin_ids_)
            shell_->unregister_plugin(id);
        builtin_ids_.clear();
        shell_->shutdown();
    }
    update([](Json& snapshot) {
        snapshot["running"] = false;
    });
    subscriptions_.clear();
    stop_jobs();
    shutdown_graphics();
}
std::shared_ptr<IUiShellService> UiShellController::shell() const {
    return shell_;
}
std::future<Json> UiShellController::submit(std::string action, Json payload) {
    return submit_action(std::move(action), std::move(payload), false);
}
} // namespace agentluo::ui_shell
namespace {
using namespace agentluo;
using ui_shell::UiShellController;
class UiShellModule final : public IModule {
    ModuleContext* context_{};
    std::shared_ptr<UiShellController> gui_;

  public:
    ModuleManifest manifest() const override {
        ModuleManifest item;
        item.id = "ui_shell";
        item.provides_services = {{IUiActionService::kServiceId, 1}, {IUiShellService::kServiceId, 1}};
        item.service_dependencies = {{IRenderOverlayHost::kServiceId, 1, true},
                                     {IKernelControlService::kServiceId, 1, false},
                                     {ILive2DService::kServiceId, 1, false},
                                     {IDisplayHost::kServiceId, 1, false},
                                     {IAuthService::kServiceId, 1, false},
                                     {IPairingService::kServiceId, 1, false},
                                     {ISyncService::kServiceId, 1, false},
                                     {IChatService::kServiceId, 1, false},
                                     {IDynamicsService::kServiceId, 1, false},
                                     {IAudioService::kServiceId, 1, false},
                                     {ICallService::kServiceId, 1, false}};
        return item;
    }
    void init(ModuleContext& context) override {
        context_ = &context;
    }
    void start() override {
        gui_ = std::make_shared<UiShellController>(*context_);
        gui_->start();
        context_->services().register_service<IUiActionService>(gui_);
        context_->services().register_service<IUiShellService>(gui_->shell());
    }
    void stop() override {
        if (gui_)
            gui_->stop();
        if (context_) {
            context_->services().unregister_service<IUiShellService>();
            context_->services().unregister_service<IUiActionService>();
        }
        gui_.reset();
    }
    void shutdown() override {
        stop();
        context_ = nullptr;
    }
};
} // 匿名命名空间
#if AGENTLUO_DYNAMIC_MODULES
AGENTLUO_EXPORT_CONTRACT_MODULE(UiShellModule)
#else
extern "C" agentluo::IModule* agentluo_create_ui_shell() {
    return new UiShellModule;
}
#endif
