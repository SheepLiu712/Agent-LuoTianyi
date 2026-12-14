#pragma once
#include <agentluo/support/audio_format.hpp>
#include <algorithm>
#include <cmath>
#include <span>

namespace agentluo::replay::detail {
inline constexpr int kPcmSampleBytes = 2;
inline constexpr float kMinPlaybackSpeed = 0.8f;
inline constexpr float kMaxPlaybackSpeed = 1.5f;
struct Pcm {
    int sample_rate_hz, channels;
    std::span<const std::byte> bytes;
};
inline std::vector<std::byte> speed_chunk(
    const Pcm& pcm, std::size_t frames, double position, std::size_t output_frames, float speed, float volume) {
    std::vector<std::byte> chunk(output_frames * pcm.channels * kPcmSampleBytes);
    // 线性插值实现变速，音调随速度变化，不做时间伸缩。
    for (std::size_t frame_index = 0; frame_index < output_frames; ++frame_index) {
        double source_position = std::min<double>(position + frame_index * speed, frames - 1);
        auto first_frame = static_cast<std::size_t>(source_position),
             next_frame = std::min(first_frame + 1, frames - 1);
        float fraction = static_cast<float>(source_position - first_frame);
        for (int channel = 0; channel < pcm.channels; ++channel) {
            auto first_sample = static_cast<std::int16_t>(audio_format::le(
                pcm.bytes, (first_frame * pcm.channels + channel) * kPcmSampleBytes, kPcmSampleBytes));
            auto next_sample = static_cast<std::int16_t>(audio_format::le(
                pcm.bytes, (next_frame * pcm.channels + channel) * kPcmSampleBytes, kPcmSampleBytes));
            auto sample =
                static_cast<std::int16_t>((first_sample + (next_sample - first_sample) * fraction) * volume);
            audio_format::put(chunk,
                              (frame_index * pcm.channels + channel) * kPcmSampleBytes,
                              static_cast<std::uint16_t>(sample),
                              kPcmSampleBytes);
        }
    }
    return chunk;
}
}
