#include "replay_service.hpp"
#include "replay_renderer.hpp"
#include <agentluo/contracts/system.hpp>

namespace agentluo::replay::detail {
ReplayService::ReplayService(std::shared_ptr<IAudioService> audio, std::shared_ptr<ISyncService> sync,
                             std::shared_ptr<IStreamingAudioDecoderService> codec, EventBus& events,
                             std::shared_ptr<auth_session::State> identity)
    : audio_(std::move(audio)), sync_(std::move(sync)), codec_(std::move(codec)), events_(events),
      identity_(std::move(identity)) {
}

ReplayService::~ReplayService() {
    shutdown();
}

void ReplayService::require_running_locked() const {
    if (session_.stopped)
        throw std::runtime_error("replay stopped");
}

void ReplayService::cancel_stream(const std::string& id) {
    if (id.empty())
        return;
    try {
        audio_->cancel_playback_stream(id);
    } catch (const std::exception& error) {
        events_.publish(SystemAlertEvent{"error", "AUDIO_REPLAY", error.what()});
    }
}

void ReplayService::run_replay_session(const Request& request, const std::string& uuid, const std::string& purpose,
                                       Prepared& prepared) {
    bool notified = false;
    std::exception_ptr failure;
    std::string message;
    try {
        const auto path = load_media_path(*sync_, request, uuid, purpose);
        ReplayRenderer renderer(session_, *audio_, request);
        const bool tts = purpose == "assistant_tts";
        codec_->decode_stream(path, tts ? 0 : 48000, tts ? 0 : 1,
            [&] { return request->cancelled(); },
            [&](std::span<const std::byte> pcm, int rate, int channels, double duration) {
                renderer.render({rate, channels, pcm}, duration, [&] {
                    if (!notified) {
                        prepared({});
                        notified = true;
                    }
                });
            });
        renderer.finish();
    } catch (const std::exception& error) {
        failure = std::current_exception();
        message = error.what();
    } catch (...) {
        failure = std::current_exception();
        message = "replay decoder failed";
    }

    std::unique_lock lock(session_.mutex);
    std::string stream = request->stream_to_drain;
    bool report = false;
    if (session_.current == request) {
        if (request->identity_changed()) {
            stream = session_.invalidate_current_session_locked("identity_changed");
        } else if (failure) {
            session_.status.last_error = message;
            stream = session_.invalidate_current_session_locked("failed");
            report = notified;
        }
    }
    lock.unlock();
    cancel_stream(stream);
    if (!notified)
        prepared(failure ? failure : std::make_exception_ptr(std::runtime_error("replay cancelled")));
    if (report)
        events_.publish(SystemAlertEvent{"error", "AUDIO_REPLAY", message});
}

std::future<void> ReplayService::play_message_audio(std::string uuid, std::string purpose) {
    if (uuid.empty() || uuid.size() > 256 || (purpose != "user_audio" && purpose != "assistant_tts"))
        throw std::invalid_argument("invalid replay uuid/purpose");
    auto prepared = std::make_shared<Prepared>([resource = resource_](std::exception_ptr error) {
        ResourceScope scope(resource);
        if (error)
            std::rethrow_exception(error);
    });
    auto result = prepared->get_future();
    auto request = std::make_shared<ReplayRequest>();
    request->identity = identity_;
    if (identity_)
        request->identity_generation = identity_->generation.load();
    std::unique_lock lock(session_.mutex);
    require_running_locked();
    auto previous = session_.invalidate_current_session_locked("replaced");
    session_.current = request;
    session_.advance_stream_locked();
    auto& status = session_.status;
    status.message_uuid = uuid;
    status.state = "playing";
    status.progress_ms = status.duration_ms = 0;
    status.last_error.clear();
    status.stop_reason.clear();
    lock.unlock();
    cancel_stream(previous);
    lock.lock();
    if (session_.current != request) {
        (*prepared)(std::make_exception_ptr(std::runtime_error("replay cancelled")));
        return result;
    }
    try {
        auto accepted = executor_.submit(
            [this, request, uuid = std::move(uuid), purpose = std::move(purpose), prepared] {
                run_replay_session(request, uuid, purpose, *prepared);
            }, 4096);
        if (accepted.wait_for(std::chrono::seconds(0)) == std::future_status::ready)
            accepted.get();
    } catch (const std::exception& error) {
        status.last_error = error.what();
        session_.invalidate_current_session_locked("failed");
        (*prepared)(std::current_exception());
    }
    return result;
}

void ReplayService::pause() {
    std::unique_lock lock(session_.mutex);
    require_running_locked();
    if (session_.status.state != "playing")
        return;
    auto previous = session_.status.stream_id;
    session_.status.state = "paused";
    session_.advance_stream_locked();
    lock.unlock();
    cancel_stream(previous);
}

void ReplayService::resume() {
    std::lock_guard lock(session_.mutex);
    require_running_locked();
    if (session_.status.state == "paused") {
        session_.status.state = "playing";
        session_.wake.notify_all();
    }
}

void ReplayService::invalidate(std::string reason) {
    std::unique_lock lock(session_.mutex);
    auto stream = session_.invalidate_current_session_locked(std::move(reason));
    lock.unlock();
    cancel_stream(stream);
}
void ReplayService::stop() {
    invalidate("stopped");
}
void ReplayService::preempt() {
    invalidate("preempted");
}
void ReplayService::shutdown() {
    std::unique_lock lock(session_.mutex);
    if (session_.stopped)
        return;
    session_.stopped = true;
    auto stream = session_.invalidate_current_session_locked("shutdown");
    lock.unlock();
    cancel_stream(stream);
    executor_.stop();
}
void ReplayService::set_volume(float value) {
    if (!std::isfinite(value) || value < 0 || value > 1)
        throw std::invalid_argument("volume must be 0..1");
    std::lock_guard lock(session_.mutex);
    require_running_locked();
    session_.status.volume = value;
}
void ReplayService::set_speed(float value) {
    if (!std::isfinite(value) || value < kMinPlaybackSpeed || value > kMaxPlaybackSpeed)
        throw std::invalid_argument("speed must be 0.8..1.5");
    std::lock_guard lock(session_.mutex);
    require_running_locked();
    session_.status.speed = value;
}
AudioReplayStatus ReplayService::status() const {
    std::lock_guard lock(session_.mutex);
    return session_.status;
}
}
