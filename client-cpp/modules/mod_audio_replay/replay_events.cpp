#include "replay_service.hpp"
#include <agentluo/contracts/call.hpp>
#include <agentluo/contracts/live2d.hpp>
#include <charconv>

namespace agentluo::replay::detail {
std::vector<EventBus::Subscription> subscribe_events(EventBus& events, std::weak_ptr<ReplayService> weak) {
    std::vector<EventBus::Subscription> subscriptions;
    subscriptions.push_back(events.subscribe<CallStateEvent>([weak](const auto& event) {
        if (event.call == CallState::Preparing || event.call == CallState::Ringing ||
            event.call == CallState::Active || event.call.state == "preparing" || event.call.state == "ringing" ||
            event.call.state == "active")
            if (auto service = weak.lock())
                service->preempt();
    }));
    subscriptions.push_back(events.subscribe<AgentStateEvent>([weak](const auto& event) {
        if (event.state == "speaking" || event.state == "talking" || event.state == "playing")
            if (auto service = weak.lock())
                service->preempt();
    }));
    subscriptions.push_back(events.subscribe<LiveAudioPreemptEvent>([weak](const auto&) {
        if (auto service = weak.lock())
            service->preempt();
    }));
    subscriptions.push_back(events.subscribe<AudioPlaybackStateEvent>([weak](const auto& event) {
        if (auto service = weak.lock())
            service->playback_terminal(event);
    }));
    return subscriptions;
}

void ReplayService::playback_terminal(const AudioPlaybackStateEvent& event) {
    constexpr std::string_view prefix = "replay:";
    if (!event.stream_id.starts_with(prefix))
        return;
    const auto suffix = std::string_view(event.stream_id).substr(prefix.size());
    const auto end = suffix.data() + suffix.size();
    std::uint64_t generation{};
    const auto parsed = std::from_chars(suffix.data(), end, generation);
    if (parsed.ec != std::errc{} || parsed.ptr != end)
        return;
    std::lock_guard lock(session_.mutex);
    if (generation != session_.generation || event.stream_id != session_.status.stream_id || !session_.current)
        return;
    switch (event.outcome) {
    case AudioPlaybackOutcome::Completed:
        session_.current->completed = true;
        session_.status.progress_ms = session_.status.duration_ms;
        session_.invalidate_current_session_locked("completed");
        break;
    case AudioPlaybackOutcome::Cancelled:
        // The renderer may have queued another block between device drain and event delivery.
        session_.current->stream_to_drain = event.stream_id;
        session_.invalidate_current_session_locked("cancelled");
        break;
    case AudioPlaybackOutcome::Failed:
        session_.current->stream_to_drain = event.stream_id;
        session_.status.last_error = event.error_message;
        session_.invalidate_current_session_locked("failed");
        break;
    }
}
}
