#pragma once
#include "media_loader.hpp"
#include <agentluo/contracts/audio.hpp>
#include <agentluo/contracts/audio_codec.hpp>
#include <agentluo/kernel/event_bus.hpp>
#include <agentluo/support/sync/bounded_executor.hpp>

namespace agentluo::replay::detail {
class ReplayService final : public IAudioReplayService {
    using Prepared = std::packaged_task<void(std::exception_ptr)>;
    std::shared_ptr<IAudioService> audio_;
    std::shared_ptr<ISyncService> sync_;
    std::shared_ptr<IStreamingAudioDecoderService> codec_;
    EventBus& events_;
    std::shared_ptr<auth_session::State> identity_;
    ResourceIdentity resource_ = current_resource_identity();
    ReplaySession session_;
    bounded::Executor executor_{64 * 1024};

    void run_replay_session(const Request&, const std::string& uuid, const std::string& purpose, Prepared&);
    void cancel_stream(const std::string& id);
    void invalidate(std::string reason);
    void require_running_locked() const;

  public:
    ReplayService(std::shared_ptr<IAudioService>, std::shared_ptr<ISyncService>,
                  std::shared_ptr<IStreamingAudioDecoderService>, EventBus&, std::shared_ptr<auth_session::State> = {});
    ~ReplayService() override;
    void playback_terminal(const AudioPlaybackStateEvent&);
    void preempt();
    void shutdown();
    std::future<void> play_message_audio(std::string uuid, std::string purpose) override;
    void pause() override;
    void resume() override;
    void stop() override;
    void set_volume(float value) override;
    void set_speed(float value) override;
    AudioReplayStatus status() const override;
};
std::vector<EventBus::Subscription> subscribe_events(EventBus&, std::weak_ptr<ReplayService>);
}
