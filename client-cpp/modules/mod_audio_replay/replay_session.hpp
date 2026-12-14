#pragma once
#include <agentluo/contracts/audio_replay.hpp>
#include <agentluo/support/auth/session.hpp>
#include <chrono>
#include <condition_variable>

namespace agentluo::replay::detail {
// A decoder request survives pauses. Each uninterrupted playback interval owns a distinct stream.
struct ReplayRequest {
    std::shared_ptr<auth_session::State> identity;
    std::uint64_t identity_generation{};
    std::atomic<bool> retired{};
    bool completed{};
    std::string stream_to_drain;
    bool identity_changed() const;
    bool cancelled() const;
};
using Request = std::shared_ptr<ReplayRequest>;

struct ReplaySession {
    mutable std::mutex mutex;
    std::condition_variable wake;
    AudioReplayStatus status;
    std::uint64_t generation{};
    Request current;
    bool stopped{};

    void advance_stream_locked();
    std::string invalidate_current_session_locked(std::string reason);
    bool await_playing(std::unique_lock<std::mutex>& lock, const Request& request);
    bool wait_for_playback_terminal_state(std::unique_lock<std::mutex>& lock, const Request& request,
                                          std::uint64_t stream);
};
}
