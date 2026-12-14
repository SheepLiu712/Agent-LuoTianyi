#pragma once
#include "playback_transform.hpp"
#include "replay_session.hpp"
#include <agentluo/contracts/audio.hpp>

namespace agentluo::replay::detail {
class ReplayRenderer {
    ReplaySession& session_;
    IAudioService& audio_;
    Request request_;
    std::uint64_t rendered_frames_{};
    int rate_{}, channels_{};

    bool enqueue(std::unique_lock<std::mutex>& lock, std::span<const std::byte> pcm, bool final);

  public:
    ReplayRenderer(ReplaySession& session, IAudioService& audio, Request request);
    void render(Pcm pcm, double duration, const std::function<void()>& accepted);
    void finish();
};
}
