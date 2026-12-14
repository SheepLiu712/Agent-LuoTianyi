/**
 * 依赖：FFmpeg 解码、容器和重采样库；功能：将本地媒体解码为有界 PCM16，保持取消和格式检查。
 */
#pragma once
#include <cstddef>
#include <cstdint>
#include <span>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#include "codec_limits.hpp"
#include "resampler.hpp"
#include <agentluo/contracts/audio_codec.hpp>
#include <agentluo/support/audio_format.hpp>
#include <filesystem>
#include <functional>
extern "C" {
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/channel_layout.h>
#include <libswresample/swresample.h>
}

namespace agentluo::codec::ffmpeg {
struct Pcm {
    int sample_rate_hz{}, channels{};
    std::vector<std::byte> bytes;
};

class DecodePipeline {
    std::function<bool()> cancelled_;
    struct Resources {
        Resources() = default;
        Resources(const Resources&) = delete;
        Resources& operator=(const Resources&) = delete;
        AVFormatContext* format = avformat_alloc_context();
        AVCodecContext* context{};
        SwrContext* resampler{};
        AVPacket* packet = av_packet_alloc();
        AVFrame* frame = av_frame_alloc();
        AVChannelLayout input_layout{}, output_layout{};
        int input_sample_rate_hz{}, input_format{};
        ~Resources() {
            av_channel_layout_uninit(&output_layout);
            av_channel_layout_uninit(&input_layout);
            av_frame_free(&frame);
            av_packet_free(&packet);
            swr_free(&resampler);
            avcodec_free_context(&context);
            if (format)
                avformat_close_input(&format);
        }
    } resources_;
    Pcm pcm_;
    bool configured_{};
    IStreamingAudioDecoderService::Sink sink_;
    std::size_t output_bytes_{};
    double duration_seconds_{};
    std::size_t decoded_limit_bytes_;

    void check_cancelled() const {
        if (cancelled_ && cancelled_())
            throw std::runtime_error("replay cancelled");
    }

    void configure(AVFrame* frame, int target_sample_rate_hz, int target_channels) {
        if (frame->sample_rate < kMinSampleRateHz || frame->sample_rate > kMaxSampleRateHz ||
            frame->ch_layout.nb_channels < 1 || frame->ch_layout.nb_channels > kMaxChannels)
            throw std::runtime_error("invalid decoded audio format");
        pcm_.sample_rate_hz = target_sample_rate_hz > 0 ? target_sample_rate_hz : frame->sample_rate;
        pcm_.channels = target_channels > 0 ? target_channels : frame->ch_layout.nb_channels;
        audio_format::validate(pcm_.sample_rate_hz, pcm_.channels, 0);
        av_channel_layout_default(&resources_.output_layout, pcm_.channels);
        check_result(av_channel_layout_copy(&resources_.input_layout, &frame->ch_layout),
              "cannot copy decoder channel layout");
        resources_.input_sample_rate_hz = frame->sample_rate;
        resources_.input_format = frame->format;
        check_result(swr_alloc_set_opts2(&resources_.resampler,
                                  &resources_.output_layout,
                                  AV_SAMPLE_FMT_S16,
                                  pcm_.sample_rate_hz,
                                  &frame->ch_layout,
                                  static_cast<AVSampleFormat>(frame->format),
                                  frame->sample_rate,
                                  0,
                                  nullptr),
              "cannot allocate replay resampler");
        check_result(swr_init(resources_.resampler), "cannot initialize replay resampler");
        configured_ = true;
    }

    void append(const std::vector<std::byte>& output, int frames) {
        const auto output_bytes = static_cast<std::size_t>(frames) * pcm_.channels * kPcmSampleBytes;
        if (!sink_ && output_bytes > decoded_limit_bytes_ - pcm_.bytes.size())
            throw std::length_error("MEMORY_BUDGET_EXCEEDED: decoded PCM limit " +
                                    std::to_string(decoded_limit_bytes_));
        if (sink_) {
            if (output_bytes)
                sink_(std::span<const std::byte>(output).first(output_bytes),
                      pcm_.sample_rate_hz,
                      pcm_.channels,
                      duration_seconds_);
        } else {
            if (pcm_.bytes.size() + output_bytes > pcm_.bytes.capacity())
                pcm_.bytes.reserve(std::min(decoded_limit_bytes_,
                                            std::max(pcm_.bytes.size() + output_bytes, pcm_.bytes.capacity() * 2)));
            pcm_.bytes.insert(pcm_.bytes.end(), output.begin(), output.begin() + output_bytes);
        }
        output_bytes_ += output_bytes;
    }

    void convert(AVFrame* frame, int target_sample_rate_hz, int target_channels) {
        check_cancelled();
        if (!configured_)
            configure(frame, target_sample_rate_hz, target_channels);
        if (frame->sample_rate != resources_.input_sample_rate_hz || frame->format != resources_.input_format ||
            av_channel_layout_compare(&resources_.input_layout, &frame->ch_layout) != 0)
            throw std::runtime_error("replay audio format changed midstream");
        // 限制解码帧本身，再按输入切片转换；极端倍率也不能产生大暂存块。
        if (av_get_bytes_per_sample(static_cast<AVSampleFormat>(frame->format)) <= 0 || frame->nb_samples < 0 ||
            static_cast<std::uint64_t>(frame->nb_samples) * frame->ch_layout.nb_channels *
                    av_get_bytes_per_sample(static_cast<AVSampleFormat>(frame->format)) >
                256 * 1024)
            throw std::length_error("MEMORY_BUDGET_EXCEEDED: decoder frame");
        const bool planar = av_sample_fmt_is_planar(static_cast<AVSampleFormat>(frame->format));
        const int sample_bytes = av_get_bytes_per_sample(static_cast<AVSampleFormat>(frame->format));
        for (int offset = 0; offset < frame->nb_samples;) {
            check_cancelled();
            const int count = std::min(128, frame->nb_samples - offset);
            const uint8_t* input[kMaxChannels]{};
            for (int plane = 0; plane < (planar ? frame->ch_layout.nb_channels : 1); ++plane)
                input[plane] = frame->extended_data[plane] + static_cast<std::size_t>(offset) * sample_bytes *
                                                                 (planar ? 1 : frame->ch_layout.nb_channels);
            const int requested = swr_get_out_samples(resources_.resampler, count);
            check_result(requested, "invalid resampler capacity");
            const int capacity = std::min(requested, static_cast<int>(64 * 1024 / (pcm_.channels * kPcmSampleBytes)));
            std::vector<std::byte> output(static_cast<std::size_t>(capacity) * pcm_.channels * kPcmSampleBytes);
            auto* target = reinterpret_cast<uint8_t*>(output.data());
            const int frames = swr_convert(resources_.resampler, &target, capacity, input, count);
            check_result(frames, "replay resample failed");
            append(output, frames);
            offset += count;
        }
    }

    void receive(int target_sample_rate_hz, int target_channels) {
        for (;;) {
            const int result = avcodec_receive_frame(resources_.context, resources_.frame);
            if (result == AVERROR(EAGAIN) || result == AVERROR_EOF)
                return;
            check_result(result, "audio decode failed");
            convert(resources_.frame, target_sample_rate_hz, target_channels);
            av_frame_unref(resources_.frame);
        }
    }

    void drain() {
        if (!configured_)
            return;
        for (;;) {
            check_cancelled();
            const int requested_frames = swr_get_out_samples(resources_.resampler, 0);
            check_result(requested_frames, "resampler drain failed");
            const int capacity_frames = std::max(
                1, std::min(requested_frames, static_cast<int>(64 * 1024 / (pcm_.channels * kPcmSampleBytes))));
            std::vector<std::byte> output(static_cast<std::size_t>(capacity_frames) * pcm_.channels * kPcmSampleBytes);
            auto target = reinterpret_cast<uint8_t*>(output.data());
            const int frames = swr_convert(resources_.resampler, &target, capacity_frames, nullptr, 0);
            check_result(frames, "resampler drain failed");
            if (!frames)
                break;
            append(output, frames);
        }
    }

    int open(const std::string& path) {
        if (std::filesystem::file_size(path) > kMaxAudioBytes)
            throw std::length_error("replay file exceeds 64 MiB");
        if (!resources_.format || !resources_.packet || !resources_.frame)
            throw std::bad_alloc();
        resources_.format->interrupt_callback = {[](void* context) noexcept -> int {
            try {
                const auto& cancelled = *static_cast<const std::function<bool()>*>(context);
                return cancelled && cancelled();
            } catch (...) {
                return 1;
            }
        }, &cancelled_};
        // 缓存媒体只允许本地文件协议，禁止跟随容器内嵌的网络地址。
        AVDictionary* options = nullptr;
        av_dict_set(&options, "protocol_whitelist", "file", 0);
        av_dict_set(&options, "probesize", "32768", 0);
        av_dict_set(&options, "analyzeduration", "1000000", 0);
        const int opened = avformat_open_input(&resources_.format, path.c_str(), nullptr, &options);
        av_dict_free(&options);
        check_result(opened, "cannot open replay container");
        resources_.format->max_index_size = 64 * 1024;
        resources_.format->max_streams = 8;
        check_result(avformat_find_stream_info(resources_.format, nullptr), "cannot inspect replay audio");
        const AVCodec* decoder = nullptr;
        const int stream = av_find_best_stream(resources_.format, AVMEDIA_TYPE_AUDIO, -1, -1, &decoder, 0);
        check_result(stream, "missing audio stream");
        const auto* parameters = resources_.format->streams[stream]->codecpar;
        if (parameters->extradata_size > 64 * 1024 || parameters->ch_layout.nb_channels > kMaxChannels ||
            parameters->sample_rate > kMaxSampleRateHz)
            throw std::length_error("MEMORY_BUDGET_EXCEEDED: codec parameters");
        resources_.context = avcodec_alloc_context3(decoder);
        if (!resources_.context)
            throw std::bad_alloc();
        check_result(avcodec_parameters_to_context(resources_.context, resources_.format->streams[stream]->codecpar),
              "invalid codec parameters");
        resources_.context->thread_count = 1;
        resources_.context->max_samples = 32768;
        check_result(avcodec_open2(resources_.context, decoder, nullptr), "cannot open audio decoder");
        const auto* audio_stream = resources_.format->streams[stream];
        if (audio_stream->duration != AV_NOPTS_VALUE)
            duration_seconds_ = audio_stream->duration * av_q2d(audio_stream->time_base);
        else if (resources_.format->duration != AV_NOPTS_VALUE)
            duration_seconds_ = static_cast<double>(resources_.format->duration) / AV_TIME_BASE;
        return stream;
    }

  public:
    DecodePipeline(const DecodePipeline&) = delete;
    DecodePipeline& operator=(const DecodePipeline&) = delete;
    explicit DecodePipeline(std::function<bool()> cancelled,
                            IStreamingAudioDecoderService::Sink sink = {},
                            std::size_t decoded_limit_bytes = 2 * 1024 * 1024)
        : cancelled_(std::move(cancelled)), sink_(std::move(sink)), decoded_limit_bytes_(decoded_limit_bytes) {
        if (!decoded_limit_bytes_ || decoded_limit_bytes_ > kMaxAudioBytes)
            throw std::invalid_argument("invalid decoded PCM memory limit");
    }
    Pcm decode(const std::string& path, int target_sample_rate_hz, int target_channels) {
        const int stream = open(path);
        for (;;) {
            check_cancelled();
            int result = av_read_frame(resources_.format, resources_.packet);
            if (result == AVERROR_EOF)
                break;
            check_result(result, "replay read failed");
            if (resources_.packet->stream_index == stream) {
                result = avcodec_send_packet(resources_.context, resources_.packet);
                if (result == AVERROR(EAGAIN)) {
                    receive(target_sample_rate_hz, target_channels);
                    result = avcodec_send_packet(resources_.context, resources_.packet);
                }
                check_result(result, "decoder rejected packet");
                receive(target_sample_rate_hz, target_channels);
            }
            av_packet_unref(resources_.packet);
        }
        int flush_result = avcodec_send_packet(resources_.context, nullptr);
        if (flush_result == AVERROR(EAGAIN)) {
            receive(target_sample_rate_hz, target_channels);
            flush_result = avcodec_send_packet(resources_.context, nullptr);
        }
        if (flush_result != AVERROR_EOF)
            check_result(flush_result, "decoder flush failed");
        receive(target_sample_rate_hz, target_channels);
        drain();
        if (!output_bytes_)
            throw std::runtime_error("empty replay audio");
        return std::move(pcm_);
    }
};

} // namespace agentluo::codec::ffmpeg
