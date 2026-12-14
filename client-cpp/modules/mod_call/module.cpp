#include "call_service.hpp"
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/audio.hpp>
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/chat.hpp>
#include <agentluo/kernel/module.hpp>
#include <agentluo/support/module_config.hpp>

namespace {
using namespace agentluo;
class CallModule final : public IModule {
    std::shared_ptr<call::detail::CallService> service_;

  public:
    ModuleManifest manifest() const override {
        ModuleManifest manifest{"call"};
        manifest.provides_services.push_back({ICallService::kServiceId, 1});
        manifest.service_dependencies = {{IAuthService::kServiceId, 1, true},
                                         {IAudioService::kServiceId, 1, true},
                                         {IChatService::kServiceId, 1, false}};
        return manifest;
    }
    void init(ModuleContext& context) override {
        service_ = std::make_shared<call::detail::CallService>(
            context.services(), context.event_bus(), runtime_config(context));
        context.services().register_service<ICallService>(service_);
    }
    void start() override {
        service_->start();
    }
    void stop() override {
        if (service_)
            service_->stop();
    }
    void shutdown() override {
        service_.reset();
    }
};
} // 匿名命名空间
#if AGENTLUO_DYNAMIC_MODULES
AGENTLUO_EXPORT_CONTRACT_MODULE(CallModule)
#else
extern "C" agentluo::IModule* agentluo_create_call() {
    return new CallModule;
}
#endif
