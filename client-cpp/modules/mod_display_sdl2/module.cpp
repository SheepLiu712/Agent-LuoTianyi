#include "display_host.hpp"
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/system.hpp>
#include <agentluo/kernel/kernel_events.hpp>
#include <agentluo/kernel/logger.hpp>
#include <agentluo/support/module_config.hpp>

namespace agentluo::display {
class DisplayModule final : public IModule {
    DisplayIdlePolicy::Now now_;
    ModuleContext* context_{};
    std::shared_ptr<DisplayHost> host_;
    EventBus::Subscription lifecycle_, controls_;

  public:
    explicit DisplayModule(DisplayIdlePolicy::Now now = DisplayIdlePolicy::Clock::now) : now_(std::move(now)) {
    }
    ModuleManifest manifest() const override {
        ModuleManifest manifest{"display_sdl2"};
        manifest.needs_main_thread_tick = true;
        manifest.provides_services = {
            {IDisplayHost::kServiceId, 1}, {IRenderOverlayHost::kServiceId, 1}, {IDisplayInputRouter::kServiceId, 1}};
        return manifest;
    }
    void init(ModuleContext& context) override {
        context_ = &context;
        host_ = std::make_shared<DisplayHost>(context, module_config(context), now_);
    }
    void start() override {
        context_->services().register_service<IDisplayHost>(host_);
        context_->services().register_service<IRenderOverlayHost>(host_);
        context_->services().register_service<IDisplayInputRouter>(host_);
        const std::weak_ptr<DisplayHost> weak = host_;
        const auto dispatcher = context_->owner_dispatcher();
        const auto owner = std::this_thread::get_id();
        controls_ = context_->event_bus().subscribe<SensorEvent>([weak, dispatcher, owner](const auto& event) {
            if (event.kind != "display.control")
                return;
            if (std::this_thread::get_id() == owner) {
                if (auto host = weak.lock())
                    host->control(event.payload);
            } else {
                const auto result = dispatcher->post([weak, payload = event.payload] {
                    if (auto host = weak.lock())
                        host->control(payload);
                });
                if (result == OwnerDispatchCode::Closed)
                    return;
                if (result == OwnerDispatchCode::QueueFull)
                    log(LogLevel::Warning, "display_sdl2", "display control dropped: owner queue full");
            }
        });
        lifecycle_ = context_->event_bus().subscribe<ModuleLifecycleEvent>([weak](const auto& event) {
            if (event.state == "stopped")
                if (auto host = weak.lock())
                    host->remove_owner(event.module_id);
        });
    }
    void tick(double delta_seconds) override {
        if (host_)
            host_->tick(delta_seconds);
    }
    void stop() override {
        controls_.reset();
        lifecycle_.reset();
        if (host_)
            host_->release();
        if (context_) {
            context_->services().unregister_service<IDisplayInputRouter>();
            context_->services().unregister_service<IRenderOverlayHost>();
            context_->services().unregister_service<IDisplayHost>();
        }
        host_.reset();
    }
    void shutdown() override {
        stop();
        context_ = nullptr;
    }
};
} // namespace agentluo::display

#if AGENTLUO_DYNAMIC_MODULES
AGENTLUO_EXPORT_CONTRACT_MODULE(agentluo::display::DisplayModule)
#else
extern "C" agentluo::IModule* agentluo_create_display_sdl2() {
    return new agentluo::display::DisplayModule;
}
#endif
