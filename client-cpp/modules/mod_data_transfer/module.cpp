#include "service.hpp"
#include <agentluo/contracts/abi.hpp>
#include <agentluo/support/module_config.hpp>

namespace agentluo::data_transfer_detail {
class DataTransferModule final : public IModule {
    std::shared_ptr<DataTransfer> service_;

  public:
    ModuleManifest manifest() const override {
        ModuleManifest manifest;
        manifest.id = "data_transfer";
        manifest.provides_services.push_back({IDataTransferService::kServiceId, 1});
        manifest.service_dependencies = {{IAuthService::kServiceId, 1, true}, {ISyncService::kServiceId, 1, false}};
        return manifest;
    }

    void init(ModuleContext& context) override {
        auto auth = context.services().find<IAuthService>();
        if (!auth)
            throw std::runtime_error("auth service missing");
        service_ = std::make_shared<DataTransfer>(auth, context.services(), runtime_config(context));
        context.services().register_service<IDataTransferService>(service_);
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
} // namespace agentluo::data_transfer_detail

#if AGENTLUO_DYNAMIC_MODULES
AGENTLUO_EXPORT_CONTRACT_MODULE(agentluo::data_transfer_detail::DataTransferModule)
#else
extern "C" agentluo::IModule* agentluo_create_data_transfer() {
    return new agentluo::data_transfer_detail::DataTransferModule;
}
#endif
