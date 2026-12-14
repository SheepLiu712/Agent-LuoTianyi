#include "replay_service.hpp"
#include <agentluo/contracts/abi.hpp>
#include <agentluo/kernel/module.hpp>

namespace {
using namespace agentluo;
using replay::detail::ReplayService;
class ReplayModule final : public IModule {
    std::shared_ptr<ReplayService> service_;
    std::vector<EventBus::Subscription> subscriptions_;

  public:
    ModuleManifest manifest() const override {
        ModuleManifest manifest{"audio_replay"};
        manifest.provides_services.push_back({IAudioReplayService::kServiceId, 1});
        manifest.service_dependencies = {{IAudioService::kServiceId, 1, true},
                                         {ISyncService::kServiceId, 1, true},
                                         {IStreamingAudioDecoderService::kServiceId, 1, true}};
        return manifest;
    }
    void init(ModuleContext& context) override {
        auto audio = context.services().find<IAudioService>();
        auto sync = context.services().find<ISyncService>();
        auto codec = context.services().find<IStreamingAudioDecoderService>();
        if (!audio || !sync || !codec)
            throw std::runtime_error("audio_replay requires audio, sync and streaming_audio_decoder services");
        auto identity = context.services().find<auth_session::State>();
        service_ = std::make_shared<ReplayService>(audio, sync, codec, context.event_bus(), identity);
        context.services().register_service<IAudioReplayService>(service_);
        subscriptions_ = replay::detail::subscribe_events(context.event_bus(), service_);
    }
    void start() override {
    }
    void stop() override {
        if (service_)
            service_->shutdown();
        subscriptions_.clear();
    }
    void shutdown() override {
        service_.reset();
    }
};
} // 匿名命名空间
#if AGENTLUO_DYNAMIC_MODULES
AGENTLUO_EXPORT_CONTRACT_MODULE(ReplayModule)
#else
extern "C" agentluo::IModule* agentluo_create_audio_replay() {
    return new ReplayModule;
}
#endif
