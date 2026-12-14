#include "auth_service.hpp"
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/auth.hpp>
#include <agentluo/kernel/module.hpp>
#include <agentluo/support/auth/session.hpp>
#include <agentluo/support/module_config.hpp>
#include <memory>
#include <utility>

namespace agentluo::auth_detail {
class AuthModule final : public IModule {
    std::shared_ptr<AuthService> service_;

  public:
    ModuleManifest manifest() const override {
        ModuleManifest manifest{"auth"};
        manifest.provides_services.push_back({IAuthService::kServiceId, 1});
        return manifest;
    }
    void init(ModuleContext& context) override {
        auto session = std::make_shared<auth_session::State>();
        context.services().register_service<auth_session::State>(session);
        service_ = std::make_shared<AuthService>(runtime_config(context), std::move(session));
        context.services().register_service<IAuthService>(service_);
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
} // namespace agentluo::auth_detail

using agentluo::auth_detail::AuthModule;
#if AGENTLUO_DYNAMIC_MODULES
AGENTLUO_EXPORT_CONTRACT_MODULE(AuthModule)
#else
extern "C" agentluo::IModule* agentluo_create_auth() {
    return new AuthModule;
}
#endif
