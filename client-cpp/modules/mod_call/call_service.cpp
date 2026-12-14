#include "call_service.hpp"
namespace agentluo::call::detail {
using namespace std::chrono_literals;
CallService::CallService(ServiceRegistry& services, EventBus& events, const Json& config)
    : events_(events), session_(std::make_shared<CallSession>(services, events, config)),
      capability_(services, config) {
}
CallService::~CallService() {
    stop();
}
void CallService::start() {
    session_->start();
    std::weak_ptr<CallSession> weak = session_;
    controls_ = events_.subscribe<CallControlEvent>([weak](const auto& event) {
        if (auto session = weak.lock())
            session->control(event);
    });
    playback_ = events_.subscribe<AudioPlaybackStateEvent>([weak](const auto& event) {
        if (auto session = weak.lock())
            session->playback_outcome(event);
    });
    watchdog_ = std::jthread([this, identity = current_resource_identity()](std::stop_token token) {
        ResourceScope scope(identity);
        std::mutex mutex;
        std::condition_variable_any wake;
        std::unique_lock lock(mutex);
        while (!token.stop_requested()) {
            wake.wait_for(lock, token, 100ms, [] {
                return false;
            });
            if (!token.stop_requested())
                session_->supervise();
        }
    });
}
void CallService::stop() {
    if (stopped_.exchange(true))
        return;
    capability_.request_stop();
    session_->request_stop();
    controls_.reset();
    playback_.reset();
    if (watchdog_.joinable()) {
        watchdog_.request_stop();
        watchdog_.join();
    }
    session_->stop();
    capability_.stop();
}
std::future<Json> CallService::check_capability(std::string character) {
    return capability_.check_capability(std::move(character));
}
void CallService::start_call(std::string character) {
    session_->start_call(std::move(character));
}
void CallService::resume_call(std::string id) {
    session_->resume_call(std::move(id));
}
void CallService::hangup(std::string reason) {
    session_->hangup(std::move(reason));
}
CallState CallService::state() const {
    return session_->state();
}
} // namespace agentluo::call::detail
