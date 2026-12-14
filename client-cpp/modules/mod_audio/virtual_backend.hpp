/**
 * 依赖：后端接口与 PCM 管线；功能：虚拟播放缓冲与输入注入，维护回调静默屏障。
 */
#pragma once
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <span>
#include <string>
#include <utility>
#include <vector>
#include "backends.hpp"
#include "memory_limits.hpp"
#include <mutex>
#include <condition_variable>

namespace agentluo::audio::detail {
class VirtualAudioBackend final : public IAudioBackend {
    mutable std::mutex mutex_;
    std::vector<std::byte> playback_;
    int sample_rate_hz_{kDefaultPlaybackSampleRateHz}, channels_{1},
        capture_sample_rate_hz_{kDefaultCaptureSampleRateHz};
    Callback callback_;
    int capture_channels_{1};
    std::condition_variable quiet_;
    std::size_t injections_{};
    std::size_t current_stream_bytes_{};
    std::string capture_stream_;
    bool mixed_capture_{};
    std::size_t flush_count_{};
    PcmConverter playback_converter_;
    std::size_t limit_bytes_;
    bool output_format_set_{};
    void append(std::span<const std::byte> bytes);

  public:
    explicit VirtualAudioBackend(const Json& config = Json::object());
    std::string name() const override;
    void begin_stream(const std::string& id) override;
    bool clear_idle_capture(const std::string& selector) override;
    void write(std::span<const std::byte> bytes, int sample_rate_hz, int channels) override;
    void finish_stream() override;
    void discard_stream() override;
    void flush_playback() override;
    void start_capture(int sample_rate_hz, int channels, Callback callback, AudioCaptureErrorCallback) override;
    void stop_capture() override;
    void inject(std::span<const std::byte> bytes, int sample_rate_hz) override;
    std::vector<std::byte> captured() const override;
    std::vector<std::byte> captured_wav() const override;
    std::size_t flush_count() const override;
};
} // 命名空间 agentluo::audio::detail
