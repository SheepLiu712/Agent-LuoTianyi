/** Internal sync identity barrier. Never hold the barrier while waiting for HTTP or refresh. */
#pragma once
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <functional>
#include <future>
#include <optional>
#include <stdexcept>
#include <string>
#include <utility>
#include <agentluo/support/sync/bounded_executor.hpp>
#include <agentluo/support/auth/authorized_request.hpp>

namespace agentluo::sync_session {
using auth_session::guard;
using auth_session::refresh;

inline AuthTokens credentials(IAuthService& auth, const std::shared_ptr<auth_session::State>& state,
                              const auth_session::Snapshot& snapshot) {
    auto lock = guard(auth, state, snapshot);
    return auth.tokens().value();
}
inline http::Response authorized(IAuthService& auth, const std::shared_ptr<auth_session::State>& state,
                                 const auth_session::Snapshot& snapshot, const std::string& method,
                                 const std::string& path, const Json& body, long timeout_ms,
                                 const std::string& ca_file, const std::atomic<bool>* cancel = nullptr,
                                 http::ResponseLimits limits = {}) {
    auth_session::Snapshot current{snapshot.generation, snapshot.server, sync_session::credentials(auth, state, snapshot)};
    return auth_session::authorized(auth, state, current, method, path, body, timeout_ms, ca_file, cancel, limits);
}

inline std::size_t retained_bytes(const auth_session::Snapshot& snapshot) {
    return snapshot.server.capacity() + snapshot.tokens.user_id.capacity() +
           snapshot.tokens.login_token.capacity() + snapshot.tokens.message_token.capacity() + sizeof(snapshot);
}
// Capture on the caller's thread (chat holds its short session barrier here), but report
// missing credentials through the future. A stopped service always rejects synchronously.
template <class Function>
auto submit(bounded::Executor& executor, IAuthService& auth,
            const std::shared_ptr<auth_session::State>& state, Function function,
            std::size_t bytes = 1024)
    -> std::future<std::invoke_result_t<Function, const auth_session::Snapshot&>> {
    using Result = std::invoke_result_t<Function, const auth_session::Snapshot&>;
    executor.require_running();
    std::optional<auth_session::Snapshot> snapshot;
    try {
        snapshot = auth_session::capture(auth, state);
    } catch (...) {
        return bounded::failure<Result>(std::current_exception(), current_resource_identity());
    }
    bytes += retained_bytes(*snapshot);
    return executor.submit(
        [&auth, state, snapshot = std::move(*snapshot), function = std::move(function)]() mutable -> Result {
            {
                auto lock = guard(auth, state, snapshot);
            }
            return function(snapshot);
        }, bytes);
}
template <class Function>
auto submit_snapshot(bounded::Executor& executor, IAuthService& auth,
                     const std::shared_ptr<auth_session::State>& state, Function function)
    -> std::future<std::invoke_result_t<Function, const auth_session::Snapshot&,
                                       const std::function<void(std::size_t)>&>> {
    using Result = std::invoke_result_t<Function, const auth_session::Snapshot&,
                                        const std::function<void(std::size_t)>&>;
    executor.require_running();
    std::optional<auth_session::Snapshot> snapshot;
    try {
        snapshot = auth_session::capture(auth, state);
    } catch (...) {
        return bounded::failure<Result>(std::current_exception(), current_resource_identity());
    }
    const auto bytes = retained_bytes(*snapshot) + 1024;
    return executor.submit_dynamic(
        [&auth, state, snapshot = std::move(*snapshot), function = std::move(function), bytes]
        (const std::function<void(std::size_t)>& reserve) mutable -> Result {
            reserve(bytes);
            {
                auto lock = guard(auth, state, snapshot);
            }
            return function(snapshot, reserve);
        }, bytes);
}
} // namespace agentluo::sync_session
