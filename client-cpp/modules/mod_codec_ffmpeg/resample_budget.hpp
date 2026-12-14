/**
 * 依赖编解码限额和标准整数；在分配前检查输出估算，并限制转换及排空的暂存块。
 */
#pragma once
#include <cstddef>
#include "codec_limits.hpp"
#include <algorithm>
#include <cstdint>
#include <stdexcept>

namespace agentluo::codec::ffmpeg {
inline constexpr int kResampleInputChunkFrames = 128;
inline constexpr std::size_t kResampleScratchBytes = 64 * 1024;

inline std::size_t
resample_estimate(std::size_t input_bytes, int input_rate, int input_channels, int output_rate, int output_channels) {
    if (input_bytes > kMaxAudioBytes)
        throw std::length_error("PCM input exceeds 64 MiB");
    if (input_rate < kMinSampleRateHz || input_rate > kMaxSampleRateHz || output_rate < kMinSampleRateHz ||
        output_rate > kMaxSampleRateHz || input_channels < 1 || input_channels > kMaxChannels || output_channels < 1 ||
        output_channels > kMaxChannels)
        throw std::invalid_argument("invalid resampler format");
    const auto input_frames = input_bytes / (input_channels * kPcmSampleBytes);
    const auto output_frames = static_cast<std::uint64_t>(input_frames) * output_rate / input_rate;
    const auto frame_bytes = static_cast<std::size_t>(output_channels) * kPcmSampleBytes;
    if (output_frames > kMaxAudioBytes / frame_bytes)
        throw std::length_error("resampled PCM exceeds 64 MiB");
    return static_cast<std::size_t>(output_frames) * frame_bytes;
}

inline int resample_block_frames(int requested,
                                 int channels,
                                 std::size_t used_bytes,
                                 std::size_t output_limit_bytes = kMaxAudioBytes) {
    if (requested < 0 || channels < 1 || channels > kMaxChannels || output_limit_bytes > kMaxAudioBytes ||
        used_bytes > output_limit_bytes)
        throw std::length_error("invalid resampler output budget");
    const auto frame_bytes = static_cast<std::size_t>(channels) * kPcmSampleBytes;
    // 多容纳一帧探测实际溢出，避免恰好到达上限时无法完成零输出排空。
    const auto probe_frames = (output_limit_bytes - used_bytes) / frame_bytes + 1;
    return static_cast<int>(std::min({static_cast<std::size_t>(std::max(kMinResampleCapacityFrames, requested)),
                                      kResampleScratchBytes / frame_bytes,
                                      probe_frames}));
}
} // 命名空间 agentluo::codec::ffmpeg
