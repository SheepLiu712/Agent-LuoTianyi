#pragma once
#include <cstdint>
#include <future>
#include <string>

namespace agentluo {
struct AudioReplayStatus {
    std::string message_uuid, state{"idle"};
    std::int64_t progress_ms{}, duration_ms{};
    float volume{1.f}, speed{1.f};
    std::uint64_t preempted_count{};
    std::string last_error, stop_reason, stream_id;
};

class IAudioReplayService {
  public:
    static constexpr const char* kServiceId = "agentluo.audio_replay.v1";
    virtual ~IAudioReplayService() = default;
    // 文件解码并就绪后完成；实际播放完成情况由 status() 反映。
    virtual std::future<void> play_message_audio(std::string message_uuid, std::string purpose) = 0;
    virtual void pause() = 0;
    virtual void resume() = 0;
    virtual void stop() = 0;
    virtual void set_volume(float volume) = 0;
    virtual void set_speed(float speed) = 0;
    virtual AudioReplayStatus status() const = 0;
};
}
