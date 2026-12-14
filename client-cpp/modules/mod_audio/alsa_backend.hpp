/**
 * 依赖：ALSA 与后端接口；功能：设备非阻塞读写、排空和采集线程管理，保持取消与停止屏障。
 */
#pragma once
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <cstdint>
#include <span>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#include "backends.hpp"
#include <alsa/asoundlib.h>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <memory>
#include <mutex>
#include <thread>

namespace agentluo::audio::detail {
class AlsaAudioBackend final : public IAudioBackend {
    std::string playback_device_, capture_device_;
    unsigned sample_rate_hz_, channels_;
    mutable std::mutex playback_mutex_;
    snd_pcm_t* playback_{};
    std::atomic<bool> capturing_{false};
    std::thread capture_thread_;
    std::atomic<std::size_t> flush_count_{};
    std::atomic<std::uint64_t> generation_{};
    std::atomic<bool> cancelled_{};
    PcmConverter playback_converter_;
    void open_playback();

  public:
    explicit AlsaAudioBackend(const Json& config)
        : playback_device_(config.value("playback_device", "default")),
          capture_device_(config.value("capture_device", "default")),
          sample_rate_hz_(config.value("playback_sample_rate", kDefaultPlaybackSampleRateHz)),
          channels_(config.value("playback_channels", 2u)) {
        audio_format::validate(sample_rate_hz_, channels_, 0);
    }
    ~AlsaAudioBackend() override;
    std::string name() const override;
    void write_converted(std::span<const std::byte> pcm);
    void write(std::span<const std::byte> buffer, int sample_rate_hz, int channels) override;
    void finish_stream() override;
    void cancel_write() override;
    void flush_playback() override;
    void start_capture(int target_sample_rate_hz, int channels, Callback callback, AudioCaptureErrorCallback on_error) override;
    void stop_capture() override;
    std::size_t flush_count() const override;
};
} // 命名空间 agentluo::audio::detail
