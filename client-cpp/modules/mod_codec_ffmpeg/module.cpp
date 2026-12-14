/**
 * 依赖：FFmpeg 与音频服务类型；功能：隔离编解码和重采样适配，保持 PCM16 与 M4A 格式契约。
 */
#include <agentluo/support/module_config.hpp>
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <functional>
#include <span>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#include "decoder.hpp"
#include "encoder.hpp"
#include <agentluo/contracts/audio_codec.hpp>
#include <agentluo/kernel/module.hpp>
#include <atomic>
namespace {
using namespace agentluo;
class Codec final : public IAudioCodecService, public IStreamingAudioDecoderService {
    std::size_t decode_bytes_, resample_bytes_, retained_limit_;
    std::atomic<std::size_t> retained_bytes_{};
    struct Operation {
        Codec& owner;
        std::size_t bytes;
        Operation(Codec& codec, std::size_t retained) : owner(codec), bytes(retained) {
            auto used = owner.retained_bytes_.load();
            do {
                if (bytes > owner.retained_limit_ - used)
                    throw std::length_error("MEMORY_BUDGET_EXCEEDED: codec operations");
            } while (!owner.retained_bytes_.compare_exchange_weak(used, used + bytes));
        }
        ~Operation() {
            owner.retained_bytes_ -= bytes;
        }
    };

  public:
    explicit Codec(const Json& config = Json::object())
        : decode_bytes_(config.value("max_decode_bytes", std::size_t{2 * 1024 * 1024})),
          resample_bytes_(config.value("max_resample_bytes", std::size_t{2 * 1024 * 1024})),
          retained_limit_(config.value("max_codec_bytes", std::size_t{6 * 1024 * 1024})) {
        if (!decode_bytes_ || decode_bytes_ > 8 * 1024 * 1024 || !resample_bytes_ ||
            resample_bytes_ > 8 * 1024 * 1024 || retained_limit_ < 512 * 1024 || retained_limit_ > 32 * 1024 * 1024)
            throw std::invalid_argument("invalid codec memory limits");
        if (retained_limit_ < 5 * 1024 * 1024 || 2 * decode_bytes_ + 512 * 1024 > retained_limit_ ||
            2 * resample_bytes_ + codec::ffmpeg::kResampleScratchBytes > retained_limit_)
            throw std::invalid_argument("codec operation limits exceed aggregate memory budget");
    }
    void decode_stream(const std::string& path,
                       int sample_rate,
                       int channels,
                       const std::function<bool()>& cancelled,
                       const Sink& sink) override {
        Operation operation(*this, 512 * 1024);
        codec::ffmpeg::DecodePipeline pipeline(cancelled, sink, decode_bytes_);
        pipeline.decode(path, sample_rate, channels);
    }
    EncodedAudio encode_pcm_to_m4a(std::span<const std::byte> bytes, int sample_rate_hz, int channels) override {
        Operation operation(*this, 5 * 1024 * 1024);
        return codec::ffmpeg::encode(bytes, sample_rate_hz, channels);
    }
    DecodedAudio decode_file_to_pcm(const std::string& path, int sample_rate_hz, int channels) override {
        Operation operation(*this, 2 * decode_bytes_ + 512 * 1024);
        const std::function<bool()> cancelled = [] {
            return false;
        };
        codec::ffmpeg::DecodePipeline pipeline(cancelled, {}, decode_bytes_);
        auto pcm = pipeline.decode(path, sample_rate_hz, channels);
        const auto duration =
            static_cast<double>(pcm.bytes.size()) / (pcm.sample_rate_hz * pcm.channels * codec::ffmpeg::kPcmSampleBytes);
        return {std::move(pcm.bytes), pcm.sample_rate_hz, pcm.channels, duration};
    }
    std::vector<std::byte> resample_pcm(std::span<const std::byte> bytes,
                                        int input_sample_rate_hz,
                                        int input_channels,
                                        int output_sample_rate_hz,
                                        int output_channels) override {
        const auto estimated_bytes = codec::ffmpeg::resample_estimate(
            bytes.size(), input_sample_rate_hz, input_channels, output_sample_rate_hz, output_channels);
        if (estimated_bytes > resample_bytes_)
            throw std::length_error("MEMORY_BUDGET_EXCEEDED: resampled PCM");
        Operation operation(*this, 2 * resample_bytes_ + codec::ffmpeg::kResampleScratchBytes);
        return codec::ffmpeg::resample(
            bytes, input_sample_rate_hz, input_channels, output_sample_rate_hz, output_channels, resample_bytes_);
    }
};
class CodecModule final : public IModule {
    std::shared_ptr<Codec> service_;

  public:
    ModuleManifest manifest() const override {
        ModuleManifest manifest{"codec_ffmpeg"};
        manifest.provides_services = {{IAudioCodecService::kServiceId, 1}, {IStreamingAudioDecoderService::kServiceId, 1}};
        return manifest;
    }
    void init(ModuleContext& context) override {
        service_ = std::make_shared<Codec>(agentluo::module_config(context));
        context.services().register_service<IAudioCodecService>(service_);
        context.services().register_service<IStreamingAudioDecoderService>(service_);
    }
    void start() override {
    }
    void stop() override {
    }
    void shutdown() override {
        service_.reset();
    }
};
} // 匿名命名空间
#if AGENTLUO_DYNAMIC_MODULES
AGENTLUO_EXPORT_CONTRACT_MODULE(CodecModule)
#else
extern "C" agentluo::IModule* agentluo_create_codec_ffmpeg() {
    return new CodecModule;
}
#endif
