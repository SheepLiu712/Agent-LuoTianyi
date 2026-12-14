/**
 * 模块间认证身份屏障；仅供插件内部使用，不扩展公共认证 ABI。
 */
#pragma once
#include <agentluo/contracts/auth.hpp>
#include <stdexcept>
#include <string>
#include <agentluo/kernel/service_registry.hpp>
#include <atomic>
#include <cstdint>
#include <mutex>

namespace agentluo::auth_session {
struct State {
    static constexpr const char* kServiceId = "agentluo.internal.auth_session.v1";
    mutable std::recursive_mutex mutex;
    std::atomic<std::uint64_t> generation{};
    std::atomic<bool> refresh_allowed{true};
};

struct Snapshot {
    std::uint64_t generation{};
    std::string server;
    AuthTokens tokens;
};

inline Snapshot capture(IAuthService& auth, const std::shared_ptr<State>& state) {
    std::unique_lock lock(state->mutex);
    const auto tokens = auth.tokens();
    if (!tokens)
        throw std::runtime_error("authentication required");
    return {state->generation.load(), auth.server_url(), *tokens};
}

inline bool matches(IAuthService& auth, const State& state, const Snapshot& snapshot) {
    const auto tokens = auth.tokens();
    return state.generation == snapshot.generation && auth.server_url() == snapshot.server && tokens &&
           tokens->user_id == snapshot.tokens.user_id;
}

inline void require(IAuthService& auth, const State& state, const Snapshot& snapshot) {
    if (!matches(auth, state, snapshot))
        throw std::runtime_error("authentication identity changed");
}

inline std::shared_ptr<State> find(ServiceRegistry& services) {
    auto state = services.find<State>();
    if (!state)
        throw std::runtime_error("internal authentication session missing");
    return state;
}
} // namespace agentluo::auth_session
