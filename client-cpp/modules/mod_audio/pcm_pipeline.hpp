/**
 * 依赖：PCM16 格式工具与标准库；功能：有状态重采样、声道转换及 WAV 文件读写，不访问设备。
 */
#pragma once
#include <cstddef>
#include <cstdint>
#include <span>
#include <stdexcept>
#include <string>
#include <vector>
#include <agentluo/support/audio_format.hpp>
#include <algorithm>
#include <cstring>
#include <fstream>
#include <iterator>

namespace agentluo::audio::detail {
inline constexpr int kPcmSampleBytes = 2;
inline constexpr int kMonoChannels = 1;
inline constexpr unsigned kDefaultPlaybackSampleRateHz = 48000;
inline constexpr int kDefaultCaptureSampleRateHz = 16000;
inline constexpr int kCaptureChunksPerSecond = 100;
inline constexpr double kPcmMinimumSample = -32768.0;
inline constexpr double kPcmMaximumSample = 32767.0;
// 跨分块保留分数采样位置与前瞻帧，整数相位累计避免采样漂移。
class PcmConverter {
    int sample_rate_hz_{}, channels_{}, target_sample_rate_hz_{}, target_channels_{};
    std::uint64_t source_phase_{}, base_frame_{}, total_frames_{};
    std::vector<std::byte> pending_;
    std::vector<std::byte> drain(bool final) {
        std::vector<std::byte> output;
        while (source_phase_ / target_sample_rate_hz_ < total_frames_) {
            const auto first_frame = source_phase_ / target_sample_rate_hz_;
            if (!final && first_frame + 1 >= total_frames_)
                break;
            const auto next_frame = std::min(first_frame + 1, total_frames_ - 1);
            const double fraction =
                static_cast<double>(source_phase_ % target_sample_rate_hz_) / target_sample_rate_hz_;
            auto sample = [&](std::uint64_t frame, int channel) {
                auto read = [&](int channel) {
                    return static_cast<double>(static_cast<std::int16_t>(audio_format::le(
                        pending_, ((frame - base_frame_) * channels_ + channel) * kPcmSampleBytes, kPcmSampleBytes)));
                };
                if (target_channels_ == 1 && channels_ > 1) {
                    double sum = 0;
                    for (int channel = 0; channel < channels_; ++channel)
                        sum += read(channel);
                    return sum / channels_;
                }
                return read(channels_ == 1 ? 0 : std::min(channel, channels_ - 1));
            };
            for (int channel = 0; channel < target_channels_; ++channel) {
                const auto first_sample = sample(first_frame, channel), next_sample = sample(next_frame, channel);
                const auto value = static_cast<std::int16_t>(std::clamp(
                    first_sample + (next_sample - first_sample) * fraction, kPcmMinimumSample, kPcmMaximumSample));
                const auto offset = output.size();
                output.resize(offset + kPcmSampleBytes);
                audio_format::put(output, offset, static_cast<std::uint16_t>(value), kPcmSampleBytes);
            }
            source_phase_ += static_cast<std::uint64_t>(sample_rate_hz_);
        }
        const auto keep_frame = std::min(source_phase_ / target_sample_rate_hz_, total_frames_);
        const auto drop_bytes = (keep_frame - base_frame_) * channels_ * kPcmSampleBytes;
        pending_.erase(pending_.begin(), pending_.begin() + static_cast<std::ptrdiff_t>(drop_bytes));
        base_frame_ = keep_frame;
        return output;
    }

  public:
    PcmConverter() = default;
    PcmConverter(const PcmConverter&) = delete;
    PcmConverter& operator=(const PcmConverter&) = delete;
    void reset() {
        sample_rate_hz_ = channels_ = target_sample_rate_hz_ = target_channels_ = 0;
        source_phase_ = base_frame_ = total_frames_ = 0;
        pending_.clear();
    }
    std::vector<std::byte> convert(std::span<const std::byte> bytes,
                                   int sample_rate_hz,
                                   int channels,
                                   int target_sample_rate_hz,
                                   int target_channels) {
        audio_format::validate(sample_rate_hz, channels, bytes.size());
        audio_format::validate(target_sample_rate_hz, target_channels, 0);
        std::vector<std::byte> prefix;
        if (sample_rate_hz != sample_rate_hz_ || channels != channels_ ||
            target_sample_rate_hz != target_sample_rate_hz_ || target_channels != target_channels_) {
            if (target_sample_rate_hz_ && target_sample_rate_hz_ == target_sample_rate_hz &&
                target_channels_ == target_channels)
                prefix = finish();
            reset();
            sample_rate_hz_ = sample_rate_hz;
            channels_ = channels;
            target_sample_rate_hz_ = target_sample_rate_hz;
            target_channels_ = target_channels;
        }
        if (sample_rate_hz == target_sample_rate_hz && channels == target_channels) {
            prefix.insert(prefix.end(), bytes.begin(), bytes.end());
            return prefix;
        }
        pending_.insert(pending_.end(), bytes.begin(), bytes.end());
        total_frames_ += bytes.size() / (channels * kPcmSampleBytes);
        auto converted = drain(false);
        prefix.insert(prefix.end(), converted.begin(), converted.end());
        return prefix;
    }
    std::vector<std::byte> finish() {
        if (!target_sample_rate_hz_)
            return {};
        auto output = drain(true);
        reset();
        return output;
    }
};
inline std::vector<std::byte> resample(
    std::span<const std::byte> data, int sample_rate_hz, int channels, int target_sample_rate_hz, int target_channels) {
    PcmConverter converter;
    auto result = converter.convert(data, sample_rate_hz, channels, target_sample_rate_hz, target_channels);
    auto tail = converter.finish();
    result.insert(result.end(), tail.begin(), tail.end());
    return result;
}
inline std::vector<std::byte> read_bytes(const std::string& path, std::size_t limit_bytes = 1024 * 1024) {
    std::ifstream stream(path, std::ios::binary);
    if (!stream)
        throw std::runtime_error("cannot read WAV");
    stream.seekg(0, std::ios::end);
    const auto count = stream.tellg();
    if (count < 0 || static_cast<std::uint64_t>(count) > limit_bytes)
        throw std::length_error("MEMORY_BUDGET_EXCEEDED: WAV file");
    stream.seekg(0);
    std::vector<std::byte> bytes(static_cast<std::size_t>(count));
    stream.read(reinterpret_cast<char*>(bytes.data()), static_cast<std::streamsize>(bytes.size()));
    if (!stream)
        throw std::runtime_error("cannot read WAV");
    return bytes;
}
inline void write_bytes(const std::string& path, std::span<const std::byte> bytes) {
    std::ofstream stream(path, std::ios::binary | std::ios::trunc);
    if (!stream)
        throw std::runtime_error("cannot write WAV");
    stream.write(reinterpret_cast<const char*>(bytes.data()), static_cast<std::streamsize>(bytes.size()));
    if (!stream)
        throw std::runtime_error("WAV write failed");
}
} // 命名空间 agentluo::audio::detail
