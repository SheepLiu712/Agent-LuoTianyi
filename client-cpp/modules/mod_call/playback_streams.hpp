#pragma once
#include "mailbox.hpp"
#include "stream_history.hpp"
#include <agentluo/contracts/call_audio_frame.hpp>

namespace agentluo::call::detail {
class PlaybackStreams {
    IAudioService& audio_;
    StreamHistory interrupted_streams_;
    StreamHistory completed_streams_;
    struct PlaybackStream {
        std::string response_;
        bool final_{}, rendered_{};
    };
    std::map<std::uint32_t, PlaybackStream> streams_;

  public:
    explicit PlaybackStreams(IAudioService& audio) : audio_(audio) {
    }
    void reset();
    void interrupt(std::uint32_t stream);
    void barge_in();
    void register_stream(const Json&);
    bool accept(const CallAudioFrame& frame);
    bool abandon(std::uint32_t stream);
    void play(const CallAudioFrame& frame);
    void rendered(std::uint32_t stream);
    std::optional<Json> confirmation(std::uint32_t stream) const;
    void confirmed(std::uint32_t stream);
    std::vector<std::uint32_t> rendered_streams() const;
};
} // namespace agentluo::call::detail
