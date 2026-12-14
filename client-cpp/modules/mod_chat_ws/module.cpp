#include "chat_service.hpp"
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/audio.hpp>
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/chat.hpp>
#include <agentluo/contracts/client_llm.hpp>
#include <agentluo/contracts/sync.hpp>
#include <agentluo/kernel/module.hpp>
#include <agentluo/support/module_config.hpp>

namespace {
using namespace agentluo;
class ChatModule final : public IModule {
    std::shared_ptr<chat::detail::ChatService> service_;
    bool auto_connect_{};

  public:
    ModuleManifest manifest() const override {
        ModuleManifest manifest{"chat_ws"};
        manifest.provides_services.push_back({IChatService::kServiceId, 1});
        manifest.service_dependencies = {{IAuthService::kServiceId, 1, true},
                                         {ISyncService::kServiceId, 1, true},
                                         {IAudioService::kServiceId, 1, false},
                                         {IAudioCodecService::kServiceId, 1, false},
                                         {IClientLlmService::kServiceId, 1, false}};
        return manifest;
    }
    void init(ModuleContext& context) override {
        auto config = runtime_config(context);
        auto_connect_ = config.value("auto_connect", true);
        service_ = std::make_shared<chat::detail::ChatService>(context.services(), context.event_bus(), config);
        context.services().register_service<IChatService>(service_);
    }
    void start() override {
        service_->start(auto_connect_);
    }
    void stop() override {
        if (service_)
            service_->stop();
    }
    void shutdown() override {
        service_.reset();
    }
};
}
#if AGENTLUO_DYNAMIC_MODULES
AGENTLUO_EXPORT_CONTRACT_MODULE(ChatModule)
#else
extern "C" agentluo::IModule* agentluo_create_chat_ws() {
    return new ChatModule;
}
#endif
