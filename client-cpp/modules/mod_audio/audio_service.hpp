#pragma once
#include "capture_controller.hpp"
#include "playback_engine.hpp"

namespace agentluo::audio::detail {
class AudioService final : public IAudioService {
    Json config_;
    MemoryLimits limits_;
    AudioMemoryBudget budget_;
    AudioMemoryBudget::Reservation virtual_memory_;
    AudioCallbacks callbacks_;
    std::mutex control_mutex_;
    std::atomic<std::shared_ptr<IAudioBackend>> backend_;
    CaptureController capture_;
    PlaybackEngine playback_;

    std::shared_ptr<IAudioBackend> require_backend() const;
    void cancel(const std::string* selector);

  public:
    AudioService(EventBus&, Json);
    ~AudioService() override;
    void stop();
    std::string backend() const override;
    void set_backend(std::string name) override;
    void flush_playback() override;
    void cancel_playback_stream(const std::string& selector) override;
    void set_volume(float value) override;
    void play_pcm(std::span<const std::byte>, int, int) override;
    void play_pcm_stream_chunk(std::string, std::span<const std::byte>, int, int, bool) override;
    void play_wav_bytes(std::span<const std::byte>) override;
    bool try_start_capture(const std::string&, int, int, AudioCaptureCallback, AudioCaptureErrorCallback = {}) override;
    void stop_capture_for_owner(const std::string&) override;
    void start_recording(int rate = 16000) override;
    std::vector<std::byte> stop_recording() override;
    void inject_input_pcm(std::span<const std::byte>, int) override;
    void inject_input_wav(std::string path) override;
    std::vector<std::byte> captured_playback_bytes() const override;
    void save_captured_playback_wav(std::string path) const override;
    std::size_t flush_count() const override;
};
}
