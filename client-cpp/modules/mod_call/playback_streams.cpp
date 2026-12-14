#include "playback_streams.hpp"
#include "wire.hpp"
namespace agentluo::call::detail {
using namespace std::chrono_literals;
void PlaybackStreams::reset() {
    streams_.clear();
    interrupted_streams_.clear();
    completed_streams_.clear();
}
void PlaybackStreams::interrupt(std::uint32_t stream) {
    interrupted_streams_.insert(stream);
    streams_.erase(stream);
    audio_.cancel_playback_stream(streams_.empty() ? "call:" : "call:" + std::to_string(stream));
}
void PlaybackStreams::barge_in() {
    for (const auto& [stream, entry] : streams_)
        interrupted_streams_.insert(stream);
    streams_.clear();
    audio_.cancel_playback_stream("call:");
}
void PlaybackStreams::register_stream(const Json& value) {
    const auto id = number(value.at("stream_id"));
    if (interrupted_streams_.contains(id))
        return;
    if (completed_streams_.contains(id))
        throw std::invalid_argument("call stream id reused");
    if (value.at("encoding") != "pcm_s16le" || value.at("sample_rate") != 24000 || value.at("channels") != 1 ||
        value.value("audio_route", std::string("CALL")) != "CALL")
        throw std::invalid_argument("unsupported call output format");
    if (streams_.size() >= Mailbox::kCompletionCount)
        throw std::length_error("too many call streams");
    if (!streams_.try_emplace(id, PlaybackStream{value.at("response_id").get<std::string>()}).second)
        throw std::invalid_argument("call stream id reused");
}
bool PlaybackStreams::accept(const CallAudioFrame& frame) {
    if (interrupted_streams_.contains(frame.stream_id) || completed_streams_.contains(frame.stream_id))
        return false;
    auto iterator = streams_.find(frame.stream_id);
    if (iterator == streams_.end() || iterator->second.final_)
        throw std::invalid_argument("audio without open stream");
    iterator->second.final_ = frame.is_final();
    return true;
}
bool PlaybackStreams::abandon(std::uint32_t stream) {
    if (!streams_.erase(stream))
        return false;
    interrupted_streams_.insert(stream);
    return true;
}
void PlaybackStreams::play(const CallAudioFrame& frame) {
    audio_.play_pcm_stream_chunk("call:" + std::to_string(frame.stream_id), frame.pcm, 24000, 1, frame.is_final());
}
void PlaybackStreams::rendered(std::uint32_t stream) {
    if (auto it = streams_.find(stream); it != streams_.end() && it->second.final_)
        it->second.rendered_ = true;
}
std::optional<Json> PlaybackStreams::confirmation(std::uint32_t stream) const {
    auto it = streams_.find(stream);
    if (it == streams_.end() || !it->second.rendered_)
        return {};
    return Json{{"type", "playback.completed"}, {"stream_id", stream}, {"response_id", it->second.response_}};
}
void PlaybackStreams::confirmed(std::uint32_t stream) {
    completed_streams_.insert(stream);
    streams_.erase(stream);
}
std::vector<std::uint32_t> PlaybackStreams::rendered_streams() const {
    std::vector<std::uint32_t> result;
    for (const auto& [id, entry] : streams_)
        if (entry.rendered_)
            result.push_back(id);
    return result;
}

} // namespace agentluo::call::detail
