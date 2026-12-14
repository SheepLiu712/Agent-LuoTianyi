#include "voice_upload.hpp"
namespace agentluo::chat::detail {
using namespace std::chrono_literals;
void VoiceUpload::validate_phase(const Json& payload) {
    auto phase = wire::text(payload, "phase");
    if (wire::text(payload, "upload_id").empty())
        throw std::invalid_argument("missing voice upload id");
    if (phase == "begin") {
        auto bytes = payload.value("byte_length", std::int64_t{});
        auto chunks = payload.value("total_chunks", std::int64_t{});
        auto duration = payload.value("duration_ms", std::int64_t{});
        if (bytes < 1 || bytes > 1048576 || chunks < 1 || chunks > 32 || duration < 500 || duration > 30500)
            throw std::length_error("invalid voice upload limits");
        if (payload.value("mime_type", "") != "audio/mp4" || payload.value("container", "") != "m4a" ||
            payload.value("codec", "") != "aac_lc")
            throw std::invalid_argument("invalid voice encoding");
    } else if (phase == "chunk") {
        const auto index = payload.value("chunk_index", std::int64_t{-1});
        if (index < 0 || index >= 32)
            throw std::invalid_argument("invalid voice chunk index");
        wire::validate_base64(payload.at("audio_base64"), wire::kVoiceChunkBytes);
    } else if (phase != "finalize" && phase != "abort")
        throw std::invalid_argument("invalid voice upload phase");
}
Json VoiceUpload::operator()() {
    auto codec = context_.services_.find<IAudioCodecService>();
    if (!codec)
        throw std::runtime_error("audio codec service unavailable: agentluo.audio_codec.v1");
    auto encoded = codec->encode_pcm_to_m4a(pcm, sample_rate_hz, 1);
    codec.reset();
    if (encoded.bytes.empty() || encoded.bytes.size() > 1048576 || encoded.duration_ms < 500 ||
        encoded.duration_ms > 30500)
        throw std::length_error("encoded voice exceeds limits");
    const std::size_t chunks = (encoded.bytes.size() + (wire::kVoiceChunkBytes - 1)) / wire::kVoiceChunkBytes;
    if (chunks > 32)
        throw std::length_error("too many voice chunks");
    auto step = [&](Json payload) {
        const bool final = payload.value("phase", std::string{}) == "finalize";
        payload["upload_id"] = id;
        if (!final && payload.at("phase") == "begin")
            validate_phase(payload);
        payload["history_epoch"] = context_.epoch();
        return deliveries_.send_durable_request(
            wire::frame("user_voice", std::move(payload), final ? id : wire::id()), deadline, snapshot);
    };
    try {
        step({{"phase", "begin"},
              {"mime_type", encoded.mime_type},
              {"container", encoded.container},
              {"codec", encoded.codec},
              {"byte_length", encoded.bytes.size()},
              {"duration_ms", encoded.duration_ms},
              {"total_chunks", chunks}});
        for (std::size_t i = 0; i < chunks; ++i)
            step({{"phase", "chunk"},
                  {"chunk_index", i},
                  {"audio_base64",
                   wire::base64(
                       std::span<const std::byte>(encoded.bytes)
                           .subspan(i * wire::kVoiceChunkBytes,
                                    std::min<std::size_t>(wire::kVoiceChunkBytes,
                                                          encoded.bytes.size() - i * wire::kVoiceChunkBytes)))}});
        return step({{"phase", "finalize"}});
    } catch (...) {
        if (context_.is_current_identity(snapshot)) {
            try {
                context_.send_for(wire::frame("user_voice", {{"phase", "abort"}, {"upload_id", id}}), snapshot);
            } catch (const std::exception&) {
            }
        }
        throw;
    }
}

} // namespace agentluo::chat::detail
