#include "audio_service.hpp"
#include <agentluo/contracts/abi.hpp>
#include <agentluo/kernel/module.hpp>
#include <agentluo/support/module_config.hpp>

namespace {
using namespace agentluo;
using audio::detail::AudioService;
class AudioModule final : public IModule {
    std::shared_ptr<AudioService> service_;

  public:
    ModuleManifest manifest() const override {
        ModuleManifest manifest{"audio"};
        manifest.provides_services.push_back({IAudioService::kServiceId, 1});
        return manifest;
    }
    void init(ModuleContext& context) override {
        service_ = std::make_shared<AudioService>(context.event_bus(), agentluo::module_config(context));
        context.services().register_service<IAudioService>(service_);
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
AGENTLUO_EXPORT_CONTRACT_MODULE(AudioModule)
#else
extern "C" agentluo::IModule* agentluo_create_audio() {
    return new AudioModule;
}
#endif
