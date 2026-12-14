#pragma once
#include "call_session.hpp"
#include "capability_client.hpp"
namespace agentluo::call::detail {
class CallService final : public ICallService {
    EventBus& events_;
    std::shared_ptr<CallSession> session_;
    CapabilityClient capability_;
    EventBus::Subscription controls_, playback_;
    std::jthread watchdog_;
    std::atomic<bool> stopped_{};

  public:
    CallService(ServiceRegistry&, EventBus&, const Json&);
    ~CallService() override;
    void start();
    void stop();
    std::future<Json> check_capability(std::string character) override;
    void start_call(std::string character) override;
    void resume_call(std::string id) override;
    void hangup(std::string reason) override;
    CallState state() const override;
};
}
