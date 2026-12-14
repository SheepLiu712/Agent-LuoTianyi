#include "replay_session.hpp"

namespace agentluo::replay::detail {
using namespace std::chrono_literals;

bool ReplayRequest::identity_changed() const {
    return identity && identity->generation != identity_generation;
}
bool ReplayRequest::cancelled() const {
    return retired || identity_changed();
}

void ReplaySession::advance_stream_locked() {
    status.stream_id = "replay:" + std::to_string(++generation);
    wake.notify_all();
}

std::string ReplaySession::invalidate_current_session_locked(std::string reason) {
    if (!current)
        return {};
    ++generation;
    if (reason == "preempted" || reason == "identity_changed")
        ++status.preempted_count;
    status.stop_reason = std::move(reason);
    status.state = "idle";
    current->retired = true;
    current.reset();
    wake.notify_all();
    return status.stream_id;
}

bool ReplaySession::await_playing(std::unique_lock<std::mutex>& lock, const Request& request) {
    while (!request->cancelled() && status.state == "paused")
        wake.wait_for(lock, 20ms);
    return !request->cancelled();
}

bool ReplaySession::wait_for_playback_terminal_state(std::unique_lock<std::mutex>& lock, const Request& request,
                                                     std::uint64_t stream) {
    // PCM is paced in real time. Allow the device drain (2 s) plus scheduling/queue slack.
    const auto deadline = std::chrono::steady_clock::now() + 5s;
    while (!request->cancelled() && generation == stream) {
        const auto now = std::chrono::steady_clock::now();
        if (now >= deadline)
            throw std::runtime_error("replay playback completion timeout");
        wake.wait_until(lock, std::min(deadline, now + 20ms));
    }
    return request->cancelled();
}
}
