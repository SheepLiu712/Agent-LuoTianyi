#pragma once
#include <agentluo/contracts/audio_codec.hpp>
#include <agentluo/contracts/client_llm.hpp>
#include <agentluo/contracts/live2d.hpp>
#include <agentluo/contracts/message.hpp>

#include "memory.hpp"
#include "wire.hpp"
#include <agentluo/contracts/audio.hpp>
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/base.hpp>
#include <agentluo/contracts/chat.hpp>
#include <agentluo/contracts/json.hpp>
#include <agentluo/contracts/sync.hpp>
#include <agentluo/contracts/system.hpp>
#include <agentluo/kernel/module.hpp>
#include <agentluo/support/async_service.hpp>
#include <agentluo/support/audio_format.hpp>
#include <agentluo/support/auth/session.hpp>
#include <cstddef>
#include <cstdint>
#include <future>
#include <optional>
#include <span>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

#include "ack_tracker.hpp"
#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <cstdlib>
#include <deque>
#include <ixwebsocket/IXSocketTLSOptions.h>
#include <ixwebsocket/IXWebSocket.h>
#include <map>
#include <set>
#include <type_traits>

namespace agentluo::chat::detail {
using namespace std::chrono_literals;
using Clock = std::chrono::steady_clock;
struct ChatContext {
    ServiceRegistry& services_;
    EventBus& events_;
    std::shared_ptr<IAuthService> auth_;
    std::shared_ptr<ISyncService> sync_;
    std::shared_ptr<auth_session::State> session_;
    std::optional<auth_session::Snapshot> connection_snapshot_;
    std::uint64_t connection_generation_{};
    // 身份代次与传输代次不同；断开请求必须在紧随其后的 connect() 之后仍然可见。
    std::uint64_t reconnect_generation_{}, connection_reconnect_generation_{}, socket_generation_{};
    std::uint64_t fatal_generation_{};
    std::string connection_server_;
    ResourceIdentity identity_ = current_resource_identity();
    ix::WebSocket websocket_;
    mutable std::mutex mutex_;
    std::condition_variable changed_;
    bool stopped_{}, connection_requested_{}, ready_{}, transport_lost_{}, authentication_sent_{}, authenticated_{},
        refresh_requested_{}, refresh_attempted_{}, fatal_{};
    std::string epoch_, rejected_token_;
    struct SwitchRequest {
        std::promise<Json> promise;
        Clock::time_point deadline;
    };
    std::map<std::string, SwitchRequest> switches_;
    void authenticate(std::uint64_t);
    bool chat_ready() const;
    void expire_switches(bool all = false);
    AckTracker acknowledgements_;
    std::uint64_t epoch_generation_ = UINT64_MAX;
    std::uint64_t ping_id_{}, pong_id_{};
    Clock::time_point last_pong_{};
    memory::Budget working_memory_;
    ChatContext(ServiceRegistry& services, EventBus& events, const Json& config);
    bool is_current_identity(const auth_session::Snapshot& snapshot) const {
        return auth_session::matches(*auth_, *session_, snapshot);
    }
    // 调用方持有 mutex_；旧 socket 的迟到控制帧不能恢复已撤销的 ready 状态。
    bool active_socket(std::uint64_t generation) const {
        return !stopped_ && connection_requested_ && generation == socket_generation_ &&
               connection_reconnect_generation_ == reconnect_generation_ && !transport_lost_ && !refresh_requested_;
    }
    template <class Predicate>
    void wait_identity(std::unique_lock<std::mutex>& lock, Clock::time_point deadline, Predicate predicate) {
        // 身份屏障不依赖聊天连接发布通知；离线时也必须及时取消旧账号任务。
        while (!predicate() && Clock::now() < deadline)
            changed_.wait_until(lock, std::min(deadline, Clock::now() + 100ms));
    }
    auto lock_and_require_identity(const auth_session::Snapshot& snapshot) const {
        std::unique_lock lock(session_->mutex);
        auth_session::require(*auth_, *session_, snapshot);
        return lock;
    }
    void validate(const auth_session::Snapshot& snapshot) const {
        auto session_lock = lock_and_require_identity(snapshot);
    }
    template <class Start> auto sync_for(const auth_session::Snapshot& snapshot, Start start) {
        // 依赖服务入口返回 future 前捕获身份；校验与捕获不可分离，等待则必须在锁外。
        // 对端执行器也会取得同一身份锁，因此调用方不能持锁等待它完成。
        auto future = [&] {
            auto session_lock = lock_and_require_identity(snapshot);
            return start();
        }();
        if constexpr (std::is_void_v<decltype(future.get())>) {
            future.get();
            validate(snapshot);
        } else {
            auto result = future.get();
            validate(snapshot);
            return result;
        }
    }
    auth_session::Snapshot connection_snapshot() {
        std::lock_guard lock(mutex_);
        if (!connection_snapshot_)
            throw std::runtime_error("chat connection has no authenticated identity");
        return *connection_snapshot_;
    }
    bool send_for(const Json& frame, const auth_session::Snapshot& snapshot, AckRegistration* ack = nullptr,
                  Clock::time_point deadline = Clock::time_point::max());
    void alert(const std::string& code, const std::string& message) noexcept {
        try {
            events_.publish(SystemAlertEvent{"error", code, message});
        } catch (...) {
            // 低内存下告警也可能分配失败，不能让异常逃出传输或监督线程。
        }
    }
    void state(const std::string& value, const std::string& detail = {}) {
        events_.publish(ConnectionStateEvent{"chat", value, detail});
    }
    bool send(const Json& frame) {
        return websocket_.sendText(frame.dump()).success;
    }
    std::string epoch() {
        std::lock_guard lock(mutex_);
        return epoch_generation_ == session_->generation ? epoch_ : std::string{};
    }
    void update_epoch(const Json& payload, const auth_session::Snapshot& snapshot) {
        auto session_lock = lock_and_require_identity(snapshot);
        if (payload.contains("history_epoch") && payload["history_epoch"].is_string()) {
            std::lock_guard lock(mutex_);
            epoch_ = payload["history_epoch"].get<std::string>();
            epoch_generation_ = snapshot.generation;
        }
    }
};

} // namespace agentluo::chat::detail
