#include "live2d_service.hpp"
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/audio.hpp>
#include <agentluo/contracts/chat.hpp>
#include <agentluo/kernel/kernel_events.hpp>
#include <agentluo/support/module_config.hpp>

namespace agentluo::live2d_detail {
class Live2DModule final : public IModule {
    ModuleContext* context_{};
    std::shared_ptr<Live2DService> service_;
    EventBus::Subscription expression_, lip_, agent_, call_, stage_, lifecycle_;

  public:
    ModuleManifest manifest() const override {
        ModuleManifest manifest{"live2d"};
        manifest.provides_services = {{ILive2DService::kServiceId, 1}};
        manifest.service_dependencies = {{IDisplayHost::kServiceId, 1, true},
                                         {IChatService::kServiceId, 1, false},
                                         {IAudioService::kServiceId, 1, false}};
        manifest.needs_main_thread_tick = false;
        return manifest;
    }
    void init(ModuleContext& context) override {
        context_ = &context;
        service_ = std::make_shared<Live2DService>(context, module_config(context));
    }
    void start() override {
        context_->services().register_service<ILive2DService>(service_);
        service_->attach();
        const std::weak_ptr<Live2DService> weak = service_;
        expression_ = context_->event_bus().subscribe<ExpressionEvent>([weak](const auto& event) {
            if (auto service = weak.lock())
                service->set_expression(event.expression);
        });
        lip_ = context_->event_bus().subscribe<LipSyncFrameEvent>([weak](const auto& event) {
            if (auto service = weak.lock())
                service->lip(event.mouth_open);
        });
        agent_ = context_->event_bus().subscribe<AgentStateEvent>([weak](const auto& event) {
            if (auto service = weak.lock())
                service->agent_state(event.state);
        });
        call_ = context_->event_bus().subscribe<CallStateEvent>([weak](const auto& event) {
            if (auto service = weak.lock())
                service->call_state(event.call.status);
        });
        stage_ = context_->event_bus().subscribe<StageBoundsEvent>([weak](const auto& event) {
            if (auto service = weak.lock())
                service->set_stage(event);
        });
        lifecycle_ = context_->event_bus().subscribe<ModuleLifecycleEvent>([weak](const auto& event) {
            if (event.module_id == "ui_shell" && event.state == "stopped")
                if (auto service = weak.lock())
                    service->set_stage({});
        });
    }
    void stop() override {
        lifecycle_.reset();
        stage_.reset();
        call_.reset();
        agent_.reset();
        expression_.reset();
        lip_.reset();
        if (service_)
            service_->release();
        if (context_)
            context_->services().unregister_service<ILive2DService>();
        service_.reset();
    }
    void shutdown() override {
        stop();
        context_ = nullptr;
    }
};
} // namespace agentluo::live2d_detail

#if AGENTLUO_DYNAMIC_MODULES
AGENTLUO_EXPORT_CONTRACT_MODULE(agentluo::live2d_detail::Live2DModule)
#else
extern "C" agentluo::IModule* agentluo_create_live2d() {
    return new agentluo::live2d_detail::Live2DModule;
}
#endif
