#include "store.hpp"
#include <agentluo/contracts/abi.hpp>
#include <agentluo/support/module_config.hpp>
namespace {
using namespace agentluo;
using sync_core::sqlite::SqliteSync;
class SqliteSyncModule final : public IModule {
    std::shared_ptr<SqliteSync> service_;

  public:
    ModuleManifest manifest() const override {
        ModuleManifest manifest{"sync_sqlite"};
        manifest.provides_services.push_back({ISyncService::kServiceId, 1});
        manifest.service_dependencies.push_back({IAuthService::kServiceId, 1, true});
        return manifest;
    }
    void init(ModuleContext& context) override {
        auto auth = context.services().find<IAuthService>();
        if (!auth)
            throw std::runtime_error("auth service missing");
        service_ = std::make_shared<SqliteSync>(
            auth, context.event_bus(), runtime_config(context), auth_session::find(context.services()));
        context.services().register_service<ISyncService>(service_);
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
} // 匿名命名空间
#if AGENTLUO_DYNAMIC_MODULES
AGENTLUO_EXPORT_CONTRACT_MODULE(SqliteSyncModule)
#else
extern "C" agentluo::IModule* agentluo_create_sync_sqlite() {
    return new SqliteSyncModule;
}
#endif
