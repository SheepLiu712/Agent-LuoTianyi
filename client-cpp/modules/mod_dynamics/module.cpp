#include "service.hpp"
#include <agentluo/contracts/abi.hpp>
#include <agentluo/support/module_config.hpp>

namespace agentluo::dynamics_detail {
class DynamicsModule final : public IModule {
    std::shared_ptr<Dynamics> service_;

  public:
    ModuleManifest manifest() const override {
        ModuleManifest manifest;
        manifest.id = "dynamics";
        manifest.provides_services.push_back({IDynamicsService::kServiceId, 1});
        manifest.service_dependencies.push_back({IAuthService::kServiceId, 1, true});
        return manifest;
    }

    void init(ModuleContext& context) override {
        auto auth = context.services().find<IAuthService>();
        if (!auth)
            throw std::runtime_error("auth service missing");
        service_ = std::make_shared<Dynamics>(
            auth, auth_session::find(context.services()), context.event_bus(), runtime_config(context));
        context.services().register_service<IDynamicsService>(service_);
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
} // namespace agentluo::dynamics_detail

#if AGENTLUO_DYNAMIC_MODULES
AGENTLUO_EXPORT_CONTRACT_MODULE(agentluo::dynamics_detail::DynamicsModule)
#else
extern "C" agentluo::IModule* agentluo_create_dynamics() {
    return new agentluo::dynamics_detail::DynamicsModule;
}
#endif
