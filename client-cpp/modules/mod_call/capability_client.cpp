#include "capability_client.hpp"
#include <agentluo/support/http_client.hpp>
namespace agentluo::call::detail {
using namespace std::chrono_literals;
CapabilityClient::CapabilityClient(ServiceRegistry& services, const Json& config)
    : auth_(services.find<IAuthService>()), session_(auth_session::find(services)),
      ca_file_(config.value("ca_file", std::string{})),
      timeout_ms_(std::clamp(config.value("timeout_ms", 10000), 100, 30000)) {
}
std::future<Json> CapabilityClient::check_capability(std::string character) {
    if (stopped_)
        throw std::runtime_error("call service stopped");
    if (character.empty())
        throw std::invalid_argument("empty character_id");
    const auto snapshot = auth_session::capture(*auth_, session_);
    return http_worker_.submit([this, character = std::move(character), snapshot] {
        if (stopped_)
            throw std::runtime_error("call service stopped");
        http::Response response;
        for (int attempt = 0;; ++attempt) {
            AuthTokens tokens;
            {
                std::unique_lock lock(session_->mutex);
                auth_session::require(*auth_, *session_, snapshot);
                tokens = *auth_->tokens();
            }
            try {
                response = http::request("GET",
                                         snapshot.server + "/call/capability?character_id=" + http::encode(character),
                                         nullptr,
                                         tokens.message_token,
                                         timeout_ms_,
                                         {},
                                         ca_file_,
                                         {},
                                         &stopped_);
            } catch (const http::CapacityError& error) {
                if (error.status != 401 || attempt != 0)
                    throw;
                response.status = 401;
            }
            if (response.status != 401 || attempt != 0)
                break;
            std::shared_future<AuthTokens> refresh;
            {
                std::unique_lock lock(session_->mutex);
                auth_session::require(*auth_, *session_, snapshot);
                refresh = auth_->refresh_message_token(tokens.message_token);
            }
            while (refresh.wait_for(20ms) == std::future_status::timeout)
                if (stopped_)
                    throw std::runtime_error("call service stopped");
            const auto refreshed = refresh.get();
            std::unique_lock lock(session_->mutex);
            auth_session::require(*auth_, *session_, snapshot);
            if (refreshed.user_id != snapshot.tokens.user_id)
                throw std::runtime_error("authentication identity changed");
        }
        auto result = response.checked();
        std::unique_lock lock(session_->mutex);
        auth_session::require(*auth_, *session_, snapshot);
        return result;
    });
}

} // namespace agentluo::call::detail
