#include "service.hpp"
#include <agentluo/contracts/abi.hpp>
#include <agentluo/support/module_config.hpp>

namespace agentluo::avatars_detail {
class AvatarsModule final : public IModule {
    std::shared_ptr<Avatars> service_;

  public:
    ModuleManifest manifest() const override {
        ModuleManifest manifest;
        manifest.id = "avatars";
        manifest.provides_services.push_back({IAvatarService::kServiceId, 1});
        manifest.service_dependencies.push_back({IAuthService::kServiceId, 1, true});
        return manifest;
    }

    void init(ModuleContext& context) override {
        auto auth = context.services().find<IAuthService>();
        if (!auth)
            throw std::runtime_error("auth service missing");
        service_ = std::make_shared<Avatars>(
            auth, auth_session::find(context.services()), context.event_bus(), runtime_config(context));
        context.services().register_service<IAvatarService>(service_);
    }

    void start() override {
    }
    void stop() override {
        if (service_)
            service_->stop();
    }
    void shutdown() override {
        service_.reset();
    }
};
} // namespace agentluo::avatars_detail

#if AGENTLUO_DYNAMIC_MODULES
AGENTLUO_EXPORT_CONTRACT_MODULE(agentluo::avatars_detail::AvatarsModule)
#else
extern "C" agentluo::IModule* agentluo_create_avatars() {
    return new agentluo::avatars_detail::AvatarsModule;
}
#endif
