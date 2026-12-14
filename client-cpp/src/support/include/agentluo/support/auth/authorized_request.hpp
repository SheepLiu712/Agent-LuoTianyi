#pragma once
#include <agentluo/support/auth/session.hpp>
#include <agentluo/support/http_client.hpp>

namespace agentluo::auth_session {
// Check identity under the session barrier, but release it before I/O and waiting on refresh.
inline auto guard(IAuthService& auth, const std::shared_ptr<auth_session::State>& state,
                  const auth_session::Snapshot& snapshot) {
    std::unique_lock lock(state->mutex);
    auth_session::require(auth, *state, snapshot);
    return lock;
}
inline AuthTokens credentials(IAuthService& auth, const std::shared_ptr<auth_session::State>& state,
                              const auth_session::Snapshot& snapshot) {
    auto lock = guard(auth, state, snapshot);
    return snapshot.tokens;
}
inline AuthTokens refresh(IAuthService& auth, const std::shared_ptr<auth_session::State>& state,
                          const auth_session::Snapshot& snapshot, const std::string& rejected) {
    std::shared_future<AuthTokens> future;
    {
        auto lock = guard(auth, state, snapshot);
        future = auth.refresh_message_token(rejected);
    }
    auto tokens = future.get();
    auto lock = guard(auth, state, snapshot);
    if (tokens.user_id != snapshot.tokens.user_id)
        throw std::runtime_error("authentication identity changed");
    return tokens;
}
inline http::Response authorized(IAuthService& auth, const std::shared_ptr<auth_session::State>& state,
                                 const auth_session::Snapshot& snapshot, const std::string& method,
                                 const std::string& path, const Json& body, long timeout_ms,
                                 const std::string& ca_file, const std::atomic<bool>* cancel = nullptr,
                                 http::ResponseLimits limits = {}) {
    auto tokens = credentials(auth, state, snapshot);
    for (int attempt = 0;; ++attempt) {
        http::Response response;
        try {
            // Fixed server and credentials prevent a concurrent switch from sending this request as B.
            response = http::request(method, snapshot.server + path, body, tokens.message_token,
                                     timeout_ms, {}, ca_file, limits, cancel);
        } catch (const http::CapacityError& error) {
            auto lock = guard(auth, state, snapshot);
            if (error.status != 401 || attempt != 0)
                throw;
            response.status = 401;
        } catch (...) {
            auto lock = guard(auth, state, snapshot);
            throw;
        }
        auto lock = guard(auth, state, snapshot);
        if (response.status != 401 || attempt != 0)
            return response;
        if (cancel && cancel->load())
            throw http::TransportError("request cancelled");
        lock.unlock();
        tokens = refresh(auth, state, snapshot, tokens.message_token);
    }
}
} // namespace agentluo::auth_session
