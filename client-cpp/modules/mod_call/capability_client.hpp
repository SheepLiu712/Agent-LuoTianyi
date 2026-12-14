#pragma once
#include <agentluo/support/async_service.hpp>
#include <agentluo/support/auth/session.hpp>

namespace agentluo::call::detail {
class CapabilityClient {
    std::shared_ptr<IAuthService> auth_;
    std::shared_ptr<auth_session::State> session_;
    std::string ca_file_;
    int timeout_ms_;
    std::atomic<bool> stopped_{};
    ServiceExecutor http_worker_;

  public:
    CapabilityClient(ServiceRegistry& services, const Json& config);
    std::future<Json> check_capability(std::string character);
    void request_stop() {
        stopped_ = true;
    }
    void stop() {
        request_stop();
        http_worker_.stop(true);
    }
};
} // namespace agentluo::call::detail
