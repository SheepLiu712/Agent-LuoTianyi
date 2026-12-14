/**
 * 依赖：FFmpeg 与音频服务类型；功能：隔离编解码和重采样适配，保持 PCM16 与 M4A 格式契约。
 */
#pragma once
#include <cstddef>
#include <span>
#include <stdexcept>
#include <string>
#include <vector>
#include "codec_limits.hpp"
#include "resample_budget.hpp"
#include <agentluo/support/audio_format.hpp>
#include <algorithm>
#include <cerrno>
#include <cstring>
#include <limits>
#include <memory>
extern "C" {
#include <libavutil/channel_layout.h>
#include <libswresample/swresample.h>
}
namespace agentluo::codec::ffmpeg {
inline void check_result(int result_code, const char* operation) {
    if (result_code < 0)
        throw std::runtime_error(std::string(operation) + ": " + std::to_string(result_code));
}
inline std::vector<std::byte> resample(std::span<const std::byte> bytes,
                                       int input_sample_rate_hz,
                                       int input_channels,
                                       int output_sample_rate_hz,
                                       int output_channels,
                                       std::size_t output_limit_bytes = kMaxAudioBytes) {
    audio_format::validate(input_sample_rate_hz, input_channels, bytes.size());
    audio_format::validate(output_sample_rate_hz, output_channels, 0);
    if (bytes.size() > kMaxAudioBytes)
        throw std::length_error("PCM input exceeds 64 MiB");
    const auto estimated_bytes = resample_estimate(
        bytes.size(), input_sample_rate_hz, input_channels, output_sample_rate_hz, output_channels);
    if (estimated_bytes > output_limit_bytes || output_limit_bytes > kMaxAudioBytes)
        throw std::length_error("MEMORY_BUDGET_EXCEEDED: resampled PCM");
    if (input_sample_rate_hz == output_sample_rate_hz && input_channels == output_channels)
        return {bytes.begin(), bytes.end()};
    AVChannelLayout input_layout{}, output_layout{};
    av_channel_layout_default(&input_layout, input_channels);
    av_channel_layout_default(&output_layout, output_channels);
    SwrContext* resampler_raw{};
    const auto result_code = swr_alloc_set_opts2(&resampler_raw,
                                                 &output_layout,
                                                 AV_SAMPLE_FMT_S16,
                                                 output_sample_rate_hz,
                                                 &input_layout,
                                                 AV_SAMPLE_FMT_S16,
                                                 input_sample_rate_hz,
                                                 0,
                                                 nullptr);
    av_channel_layout_uninit(&input_layout);
    av_channel_layout_uninit(&output_layout);
    std::unique_ptr<SwrContext, void (*)(SwrContext*)> resampler(resampler_raw, [](SwrContext* resource) {
        swr_free(&resource);
    });
    check_result(result_code, "allocate resampler");
    check_result(swr_init(resampler_raw), "initialize resampler");
    std::vector<std::byte> result;
    result.reserve(estimated_bytes);
    const auto output_frame_bytes = static_cast<std::size_t>(output_channels) * kPcmSampleBytes;
    auto append = [&](const uint8_t** input, int count) {
        int capacity = swr_get_out_samples(resampler_raw, count);
        check_result(capacity, "resampler capacity");
        capacity = resample_block_frames(capacity, output_channels, result.size(), output_limit_bytes);
        std::vector<std::byte> block(static_cast<std::size_t>(capacity) * output_frame_bytes);
        auto* target = reinterpret_cast<uint8_t*>(block.data());
        const int converted_frames = swr_convert(resampler_raw, &target, capacity, input, count);
        check_result(converted_frames, "convert PCM");
        const auto converted_bytes = static_cast<std::size_t>(converted_frames) * output_frame_bytes;
        if (converted_bytes > output_limit_bytes - result.size())
            throw std::length_error("MEMORY_BUDGET_EXCEEDED: resampled PCM");
        if (result.size() + converted_bytes > result.capacity())
            result.reserve(
                std::min(output_limit_bytes, std::max(result.size() + converted_bytes, result.capacity() * 2)));
        result.insert(result.end(),
                      block.begin(),
                      block.begin() +
                          static_cast<std::ptrdiff_t>(converted_frames) * output_channels * kPcmSampleBytes);
        return converted_frames;
    };
    if (!bytes.empty()) {
        const auto input_frame_bytes = static_cast<std::size_t>(input_channels) * kPcmSampleBytes;
        const auto input_frames = bytes.size() / input_frame_bytes;
        for (std::size_t offset = 0; offset < input_frames; offset += kResampleInputChunkFrames) {
            const auto* input = reinterpret_cast<const uint8_t*>(bytes.data() + offset * input_frame_bytes);
            append(&input,
                   static_cast<int>(std::min<std::size_t>(kResampleInputChunkFrames, input_frames - offset)));
        }
    }
    while (append(nullptr, 0) > 0) {
    }
    return result;
}
} // 命名空间 agentluo::codec::ffmpeg
