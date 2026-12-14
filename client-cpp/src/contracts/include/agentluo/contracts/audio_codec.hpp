#pragma once
#include <cstddef>
#include <cstdint>
#include <functional>
#include <span>
#include <string>
#include <vector>

namespace agentluo {
struct EncodedAudio {
    std::vector<std::byte> bytes;
    std::int64_t duration_ms{};
    std::string mime_type{"audio/mp4"}, container{"m4a"}, codec{"aac_lc"};
};

struct DecodedAudio {
    std::vector<std::byte> pcm_s16le;
    int sample_rate{0};
    int channels{0};
    double duration_sec{0.0};
};

class IAudioCodecService {
  public:
    static constexpr const char* kServiceId = "agentluo.audio_codec.v1";
    virtual ~IAudioCodecService() = default;
    // 将输入 PCM s16le 缩混/重采样为 AAC-LC 44100 Hz 单声道 M4A。
    virtual EncodedAudio encode_pcm_to_m4a(std::span<const std::byte> pcm_s16le, int sample_rate, int channels = 1) = 0;
    // 目标值非正时保留源格式。
    virtual DecodedAudio
    decode_file_to_pcm(const std::string& path, int target_sample_rate = 0, int target_channels = 0) = 0;
    virtual std::vector<std::byte> resample_pcm(
        std::span<const std::byte> pcm_s16le, int in_rate, int in_channels, int out_rate, int out_channels) = 0;
};

class IStreamingAudioDecoderService {
  public:
    static constexpr const char* kServiceId = "agentluo.streaming_audio_decoder.v1";
    using Sink = std::function<void(std::span<const std::byte>, int, int, double)>;
    virtual ~IStreamingAudioDecoderService() = default;
    virtual void decode_stream(const std::string& path,
                               int sample_rate,
                               int channels,
                               const std::function<bool()>& cancelled,
                               const Sink& sink) = 0;
};
}
