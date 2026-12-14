/**
 * 依赖：FFmpeg 与音频服务类型；功能：隔离编解码和重采样适配，保持 PCM16 与 M4A 格式契约。
 */
#pragma once
#include <agentluo/contracts/audio_codec.hpp>
#include <cstddef>
#include <cstdint>
#include <span>
#include <stdexcept>
#include <vector>
#include "resampler.hpp"
extern "C" {
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/error.h>
#include <libavutil/mem.h>
}
#include <limits>

namespace agentluo::codec::ffmpeg {
struct EncoderOutput {
    AVFormatContext* resource;
    ~EncoderOutput() {
        if (resource) {
            if (resource->pb) {
                uint8_t* buffer{};
                avio_close_dyn_buf(resource->pb, &buffer);
                av_free(buffer);
                resource->pb = nullptr;
            }
            avformat_free_context(resource);
        }
    }
};

inline void
receive_encoder_packets(AVCodecContext* context, AVPacket* packet, AVStream* stream, AVFormatContext* format) {
    for (;;) {
        const int result_code = avcodec_receive_packet(context, packet);
        if (result_code == AVERROR(EAGAIN) || result_code == AVERROR_EOF)
            break;
        check_result(result_code, "receive AAC packet");
        constexpr std::int64_t maximum_container_bytes = 2 * 1024 * 1024;
        const auto position = avio_tell(format->pb);
        if (position < 0 || packet->size < 0 || packet->size > maximum_container_bytes - 64 * 1024 ||
            position > maximum_container_bytes - 64 * 1024 - packet->size)
            throw std::length_error("MEMORY_BUDGET_EXCEEDED: AAC container");
        av_packet_rescale_ts(packet, context->time_base, stream->time_base);
        packet->stream_index = stream->index;
        check_result(av_interleaved_write_frame(format, packet), "write AAC packet");
        av_packet_unref(packet);
    }
}
inline void configure_encoder(AVCodecContext* context, const AVCodec* codec) {
    context->sample_rate = kAacSampleRateHz;
    context->sample_fmt = AV_SAMPLE_FMT_FLTP;
    context->bit_rate = kAacBitRateBitsPerSecond;
    av_channel_layout_default(&context->ch_layout, kAacChannels);
    context->time_base = AVRational{1, kAacSampleRateHz};
#if defined(AV_PROFILE_AAC_LOW)
    context->profile = AV_PROFILE_AAC_LOW;
#else
    context->profile = FF_PROFILE_AAC_LOW;
#endif
    context->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
    check_result(avcodec_open2(context, codec, nullptr), "avcodec_open2 AAC");
}
inline AVStream* open_encoder_output(AVFormatContext* format, AVCodecContext* context) {
    AVStream* stream = avformat_new_stream(format, nullptr);
    if (!stream)
        throw std::bad_alloc();
    stream->time_base = context->time_base;
    check_result(avcodec_parameters_from_context(stream->codecpar, context), "AAC codec parameters");
    check_result(avio_open_dyn_buf(&format->pb), "open memory AVIO");
    check_result(avformat_write_header(format, nullptr), "MP4 header");
    return stream;
}
inline int
allocate_encoder_resampler(SwrContext** resampler_raw, AVCodecContext* context, int sample_rate_hz, int channels) {
    AVChannelLayout input{};
    av_channel_layout_default(&input, channels);
    const int result_code = swr_alloc_set_opts2(resampler_raw,
                                                &context->ch_layout,
                                                context->sample_fmt,
                                                kAacSampleRateHz,
                                                &input,
                                                AV_SAMPLE_FMT_S16,
                                                sample_rate_hz,
                                                0,
                                                nullptr);
    av_channel_layout_uninit(&input);
    return result_code;
}
inline EncodedAudio finish_encoder_output(AVFormatContext* format, int samples, int sample_rate_hz) {
    uint8_t* bytes{};
    const int length = avio_close_dyn_buf(format->pb, &bytes);
    format->pb = nullptr;
    std::unique_ptr<uint8_t, void (*)(uint8_t*)> memory(bytes, [](uint8_t* resource) {
        av_free(resource);
    });
    check_result(length, "close MP4 AVIO");
    if (length > 2 * 1024 * 1024)
        throw std::length_error("MEMORY_BUDGET_EXCEEDED: AAC container");
    EncodedAudio result;
    result.duration_ms = static_cast<std::int64_t>(samples) * kMillisecondsPerSecond / sample_rate_hz;
    result.bytes.resize(length);
    std::memcpy(result.bytes.data(), bytes, length);
    return result;
}
// 可寻址的动态 AVIO 缓冲允许 MP4 封装器写入完整 moov 元数据。
inline EncodedAudio encode(std::span<const std::byte> pcm, int sample_rate_hz, int channels) {
    audio_format::validate(sample_rate_hz, channels, pcm.size());
    if (pcm.empty() || pcm.size() > kMaxAudioBytes ||
        pcm.size() / static_cast<std::size_t>(channels * kPcmSampleBytes) >
            static_cast<std::size_t>(sample_rate_hz) * kMaxEncodeDurationSeconds)
        throw std::invalid_argument("empty/oversize encoder input (maximum 120 seconds)");
    const auto* codec = avcodec_find_encoder(AV_CODEC_ID_AAC);
    if (!codec)
        throw std::runtime_error("AAC encoder unavailable");
    std::unique_ptr<AVCodecContext, void (*)(AVCodecContext*)> context(avcodec_alloc_context3(codec),
                                                                       [](AVCodecContext* resource) {
                                                                           avcodec_free_context(&resource);
                                                                       });
    if (!context)
        throw std::bad_alloc();
    configure_encoder(context.get(), codec);
    AVFormatContext* format{};
    check_result(avformat_alloc_output_context2(&format, nullptr, "ipod", nullptr), "alloc MP4");
    EncoderOutput output{format};
    AVStream* stream = open_encoder_output(format, context.get());
    SwrContext* resampler_raw{};
    const int result_code = allocate_encoder_resampler(&resampler_raw, context.get(), sample_rate_hz, channels);
    std::unique_ptr<SwrContext, void (*)(SwrContext*)> resampler(resampler_raw, [](SwrContext* resource) {
        swr_free(&resource);
    });
    check_result(result_code, "encoder resampler");
    check_result(swr_init(resampler_raw), "encoder swr_init");
    const int samples = static_cast<int>(pcm.size() / (channels * kPcmSampleBytes));
    std::unique_ptr<AVFrame, void (*)(AVFrame*)> frame(av_frame_alloc(), [](AVFrame* resource) {
        av_frame_free(&resource);
    });
    std::unique_ptr<AVPacket, void (*)(AVPacket*)> packet(av_packet_alloc(), [](AVPacket* resource) {
        av_packet_free(&resource);
    });
    if (!frame || !packet)
        throw std::bad_alloc();
    // 转换块直接喂编码器，只保留一个 AAC 帧和一个有界重采样块。
    const int frame_size = context->frame_size;
    if (frame_size <= 0 || frame_size > 8192)
        throw std::length_error("MEMORY_BUDGET_EXCEEDED: AAC frame");
    frame->format = context->sample_fmt;
    frame->sample_rate = kAacSampleRateHz;
    frame->nb_samples = frame_size;
    check_result(av_channel_layout_copy(&frame->ch_layout, &context->ch_layout), "frame layout");
    check_result(av_frame_get_buffer(frame.get(), 0), "frame buffer");
    std::vector<float> pending;
    pending.reserve(static_cast<std::size_t>(frame_size));
    std::int64_t timestamp{};
    auto send = [&] {
        frame->nb_samples = frame_size;
        check_result(av_frame_make_writable(frame.get()), "writable AAC frame");
        std::memset(frame->data[0], 0, static_cast<std::size_t>(frame_size) * sizeof(float));
        std::memcpy(frame->data[0], pending.data(), pending.size() * sizeof(float));
        frame->nb_samples = static_cast<int>(pending.size());
        frame->pts = timestamp;
        timestamp += frame->nb_samples;
        check_result(avcodec_send_frame(context.get(), frame.get()), "send AAC frame");
        receive_encoder_packets(context.get(), packet.get(), stream, format);
        pending.clear();
    };
    auto convert = [&](const uint8_t** input, int count) {
        constexpr int capacity = 8192;
        std::vector<float> converted(capacity);
        auto* target = reinterpret_cast<uint8_t*>(converted.data());
        const int frames = swr_convert(resampler_raw, &target, capacity, input, count);
        check_result(frames, "encoder swr_convert");
        for (int offset = 0; offset < frames;) {
            const auto copied = std::min<std::size_t>(frame_size - pending.size(), frames - offset);
            pending.insert(pending.end(), converted.begin() + offset, converted.begin() + offset + copied);
            offset += static_cast<int>(copied);
            if (pending.size() == static_cast<std::size_t>(frame_size))
                send();
        }
        return frames;
    };
    const auto input_frame_bytes = static_cast<std::size_t>(channels) * kPcmSampleBytes;
    for (int offset = 0; offset < samples; offset += 128) {
        const auto* input = reinterpret_cast<const uint8_t*>(pcm.data() + offset * input_frame_bytes);
        convert(&input, std::min(128, samples - offset));
    }
    while (convert(nullptr, 0) > 0) {
    }
    if (!pending.empty())
        send();
    check_result(avcodec_send_frame(context.get(), nullptr), "flush AAC");
    receive_encoder_packets(context.get(), packet.get(), stream, format);
    check_result(av_write_trailer(format), "MP4 trailer");
    return finish_encoder_output(format, samples, sample_rate_hz);
}
} // 命名空间 agentluo::codec::ffmpeg
