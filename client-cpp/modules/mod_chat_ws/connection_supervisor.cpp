#include "connection_supervisor.hpp"
namespace agentluo::chat::detail {
using namespace std::chrono_literals;
ChatContext::ChatContext(ServiceRegistry& services, EventBus& events, const Json& config)
    : services_(services), events_(events), auth_(services.find<IAuthService>()), sync_(services.find<ISyncService>()),
      session_(auth_session::find(services)),
      working_memory_(std::clamp<std::int64_t>(
          config.value("working_memory_bytes", std::int64_t{2 * 1024 * 1024}), 64 * 1024, 8 * 1024 * 1024)) {
    if (!auth_ || !sync_)
        throw std::runtime_error("chat requires auth and sync");
}
bool ChatContext::send_for(const Json& frame, const auth_session::Snapshot& snapshot, AckRegistration* ack,
                           Clock::time_point deadline) {
    const auto encoded = frame.dump();
    bool sent;
    {
        auto session_lock = lock_and_require_identity(snapshot);
        std::lock_guard lock(mutex_);
        if (ack && (ack->ready() || Clock::now() >= deadline || !ready_ || !authenticated_))
            return false;
        if (!connection_snapshot_ || connection_snapshot_->generation != snapshot.generation || !ready_ ||
            !authenticated_)
            throw std::runtime_error("chat identity is not ready");
        // mutex_ 固定已认证的旧连接；释放身份锁后也不能把帧交给新账号的 socket。
        session_lock.unlock();
        if (ack)
            ack->begin_attempt();
        sent = websocket_.sendText(encoded).success;
    }
    validate(snapshot);
    return sent;
}
void ChatContext::authenticate(std::uint64_t socket_generation) {
    std::unique_lock session_lock(session_->mutex);
    {
        std::lock_guard lock(mutex_);
        if (!active_socket(socket_generation) || connection_generation_ != session_->generation ||
            connection_server_ != auth_->server_url() || authentication_sent_)
            return;
    }
    auto tokens = auth_->tokens();
    if (!tokens) {
        {
            std::lock_guard lock(mutex_);
            if (!active_socket(socket_generation))
                return;
            refresh_requested_ = true;
            rejected_token_.clear();
        }
        changed_.notify_all();
        session_lock.unlock();
        websocket_.close();
        return;
    }
    const auto snapshot = auth_session::capture(*auth_, session_);
    {
        std::lock_guard lock(mutex_);
        if (!active_socket(socket_generation) ||
            (connection_snapshot_ && connection_snapshot_->generation != snapshot.generation))
            return;
        connection_snapshot_ = snapshot;
        rejected_token_ = snapshot.tokens.message_token;
        session_lock.unlock();
        authentication_sent_ = send(wire::authentication(snapshot.tokens));
        if (!authentication_sent_) {
            transport_lost_ = true;
            changed_.notify_all();
        }
    }
    validate(snapshot);
}
bool ChatContext::chat_ready() const {
    std::lock_guard lock(mutex_);
    return authenticated_ && ready_ && connection_snapshot_ && is_current_identity(*connection_snapshot_);
}
void ChatContext::expire_switches(bool all) {
    for (auto it = switches_.begin(); it != switches_.end();) {
        if (all || Clock::now() >= it->second.deadline) {
            it->second.promise.set_exception(
                std::make_exception_ptr(std::runtime_error("call switch timeout/disconnected")));
            it = switches_.erase(it);
        } else
            ++it;
    }
}
void ConnectionSupervisor::run_connection(int& delay_seconds) {
    std::optional<auth_session::Snapshot> snapshot;
    std::string server;
    std::uint64_t socket_generation{};
    {
        std::unique_lock session_lock(context_.session_->mutex);
        if (context_.auth_->tokens())
            snapshot = auth_session::capture(*context_.auth_, context_.session_);
        server = context_.auth_->server_url();
        std::lock_guard lock(context_.mutex_);
        if (context_.stopped_ || !context_.connection_requested_)
            return;
        if (context_.connection_generation_ != context_.session_->generation || context_.connection_server_ != server) {
            context_.epoch_.clear();
            context_.rejected_token_.clear();
            context_.expire_switches(true);
            context_.refresh_requested_ = false;
            context_.refresh_attempted_ = false;
        }
        context_.connection_snapshot_ = snapshot;
        context_.connection_generation_ = context_.session_->generation;
        context_.connection_server_ = server;
        context_.connection_reconnect_generation_ = context_.reconnect_generation_;
        socket_generation = ++context_.socket_generation_;
        context_.transport_lost_ = false;
        context_.authentication_sent_ = false;
        context_.authenticated_ = false;
        context_.ready_ = false;
    }
    // stop() 已在上轮结束时 join；每次 start 绑定独立代次，不复用旧握手状态。
    context_.websocket_.setOnMessageCallback([this, socket_generation](const ix::WebSocketMessagePtr& message) {
        inbound_.on_websocket_message(message, socket_generation);
    });
    context_.websocket_.setUrl(wire::websocket_url(server));
    context_.state("connecting");
    context_.websocket_.start();
    auto next_ping = Clock::now() + wire::kPingInterval;
    auto next_recovery = Clock::now() + 2s;
    const auto handshake_deadline = Clock::now() + wire::kHandshakeTimeout;
    for (;;) {
        std::unique_lock lock(context_.mutex_);
        context_.changed_.wait_for(lock, 100ms, [&] {
            return context_.stopped_ || !context_.connection_requested_ ||
                   context_.connection_reconnect_generation_ != context_.reconnect_generation_ ||
                   context_.transport_lost_ || context_.refresh_requested_;
        });
        if (context_.stopped_ || !context_.connection_requested_ ||
            context_.connection_reconnect_generation_ != context_.reconnect_generation_ || context_.transport_lost_ ||
            context_.refresh_requested_)
            break;
        if (context_.connection_generation_ != context_.session_->generation ||
            (context_.connection_snapshot_ && !context_.is_current_identity(*context_.connection_snapshot_))) {
            context_.ready_ = false;
            context_.authenticated_ = false;
            context_.epoch_.clear();
            context_.expire_switches(true);
            context_.refresh_requested_ = false;
            context_.rejected_token_.clear();
            break;
        }
        context_.expire_switches();
        if (context_.ready_)
            delay_seconds = 2;
        if (context_.ready_ && Clock::now() >= next_recovery) {
            next_recovery = Clock::now() + 2s;
            lock.unlock();
            deliveries_.queue_recovery();
            continue;
        }
        if ((!context_.ready_ && Clock::now() > handshake_deadline) ||
            (context_.ready_ && Clock::now() - context_.last_pong_ > wire::kPongTimeout)) {
            lock.unlock();
            context_.websocket_.close();
            break;
        }
        if (context_.ready_ && Clock::now() >= next_ping) {
            const auto id = ++context_.ping_id_;
            next_ping = Clock::now() + wire::kPingInterval;
            lock.unlock();
            context_.send({{"type", "hb_ping"}, {"payload", {{"ping_id", id}}}});
        }
    }
}
void ConnectionSupervisor::refresh_connection() {
    bool refresh = false;
    std::string token;
    std::optional<auth_session::Snapshot> snapshot;
    std::uint64_t generation{}, reconnect_generation{};
    {
        std::lock_guard lock(context_.mutex_);
        context_.expire_switches(true);
        context_.ready_ = false;
        context_.authentication_sent_ = false;
        context_.authenticated_ = false;
        refresh = context_.refresh_requested_ && !context_.stopped_ && context_.connection_requested_ &&
                  context_.connection_reconnect_generation_ == context_.reconnect_generation_;
        context_.refresh_requested_ = false;
        token = context_.rejected_token_;
        snapshot = context_.connection_snapshot_;
        generation = context_.connection_generation_;
        reconnect_generation = context_.connection_reconnect_generation_;
    }
    context_.changed_.notify_all();
    context_.state("disconnected");
    if (refresh) {
        try {
            std::shared_future<AuthTokens> refresh_future;
            {
                std::unique_lock session_lock(context_.session_->mutex);
                if (generation != context_.session_->generation ||
                    (snapshot && !context_.is_current_identity(*snapshot)))
                    return;
                {
                    std::lock_guard lock(context_.mutex_);
                    if (context_.stopped_ || !context_.connection_requested_ ||
                        reconnect_generation != context_.reconnect_generation_)
                        return;
                    // 仅实际发起刷新才消耗一次机会；传输重试保留它，chat.ready 才清除它。
                    if (context_.refresh_attempted_)
                        throw std::runtime_error("authentication rejected after refresh");
                    context_.refresh_attempted_ = true;
                }
                refresh_future = context_.auth_->refresh_message_token(token);
            }
            refresh_future.get();
        } catch (const std::exception& error) {
            {
                std::unique_lock session_lock(context_.session_->mutex);
                std::lock_guard lock(context_.mutex_);
                if (generation != context_.session_->generation ||
                    reconnect_generation != context_.reconnect_generation_ || context_.stopped_ ||
                    !context_.connection_requested_)
                    return;
                context_.fatal_ = true;
                context_.fatal_generation_ = generation;
            }
            context_.changed_.notify_all();
            context_.alert("CHAT_AUTH_FAILED", error.what());
        }
    }
}
void ConnectionSupervisor::supervise() {
    ResourceScope scope(context_.identity_);
    int delay_seconds = 2;
    for (;;) {
        {
            std::unique_lock lock(context_.mutex_);
            if (context_.fatal_ && context_.fatal_generation_ != context_.session_->generation) {
                context_.fatal_ = false;
                context_.refresh_attempted_ = false;
                context_.refresh_requested_ = false;
            }
            context_.changed_.wait_for(lock, 100ms, [&] {
                return context_.stopped_ || (context_.connection_requested_ && !context_.fatal_ &&
                                             (context_.auth_->tokens() || context_.session_->refresh_allowed));
            });
            if (context_.stopped_)
                break;
            if (!context_.connection_requested_ || context_.fatal_ ||
                (!context_.auth_->tokens() && !context_.session_->refresh_allowed))
                continue;
        }
        try {
            run_connection(delay_seconds);
        } catch (const std::exception& error) {
            context_.alert("CHAT_CONNECT", error.what());
        }
        context_.websocket_.stop(); // 仅监督线程启动和停止传输，套接字回调不能执行线程等待。
        if (!inbound_.reset_inbound())
            break;
        try {
            refresh_connection();
        } catch (const std::exception& error) {
            context_.alert("CHAT_CONNECT", error.what());
        } catch (...) {
            context_.alert("CHAT_CONNECT", "unknown connection refresh failure");
        }
        std::unique_lock lock(context_.mutex_);
        if (context_.stopped_)
            break;
        // 显式重连和账号切换不承受网络失败退避；ready 可能先于监督线程被 disconnect 清除。
        if (context_.connection_reconnect_generation_ != context_.reconnect_generation_ ||
            context_.connection_generation_ != context_.session_->generation) {
            delay_seconds = 2;
            continue;
        }
        context_.wait_identity(lock, Clock::now() + std::chrono::seconds(delay_seconds), [&] {
            return context_.stopped_ || !context_.connection_requested_ || context_.fatal_ ||
                   context_.connection_reconnect_generation_ != context_.reconnect_generation_ ||
                   context_.connection_generation_ != context_.session_->generation;
        });
        delay_seconds = std::min(delay_seconds * 2, 30);
    }
    context_.websocket_.stop();
}
ConnectionSupervisor::ConnectionSupervisor(ChatContext& context,
                                           DeliveryOutbox& deliveries,
                                           InboundDispatcher& inbound,
                                           const Json& config)
    : context_(context), deliveries_(deliveries), inbound_(inbound) {
    context_.websocket_.disableAutomaticReconnection();
    context_.websocket_.setHandshakeTimeout(10);
    context_.websocket_.setMaxMessageSize(
        std::clamp<std::int64_t>(config.value("max_message_bytes", std::int64_t{256 * 1024}), 16 * 1024, 1024 * 1024));
    context_.websocket_.disablePerMessageDeflate();
    auto ca_file = config.value("ca_file", std::string{});
    if (ca_file.empty())
        if (const char* env = std::getenv("AGENTLUO_CA_FILE"))
            ca_file = env;
    if (!ca_file.empty()) {
        ix::SocketTLSOptions tls;
        tls.caFile = ca_file;
        context_.websocket_.setTLSOptions(tls);
    }
    connection_ = std::thread([this] {
        try {
            supervise();
        } catch (const std::exception& error) {
            context_.alert("CHAT_CONNECT", error.what());
        } catch (...) {
            context_.alert("CHAT_CONNECT", "unknown supervisor failure");
        }
        {
            std::lock_guard lock(context_.mutex_);
            context_.ready_ = false;
            context_.authenticated_ = false;
            context_.transport_lost_ = true;
        }
        context_.changed_.notify_all();
        try {
            context_.websocket_.stop();
        } catch (...) {
        }
    });
}
bool ConnectionSupervisor::stop() {
    {
        std::lock_guard lock(context_.mutex_);
        if (context_.stopped_)
            return false;
        context_.stopped_ = true;
        context_.expire_switches(true);
        context_.connection_requested_ = false;
        context_.ready_ = false;
    }
    context_.changed_.notify_all();
    if (connection_.joinable())
        connection_.join();
    return true;
}
void ConnectionSupervisor::connect() {
    {
        std::lock_guard lock(context_.mutex_);
        if (context_.stopped_)
            throw std::runtime_error("chat stopped");
        if (!context_.connection_requested_ || context_.fatal_) {
            ++context_.reconnect_generation_;
            context_.refresh_attempted_ = false;
            context_.refresh_requested_ = false;
        }
        context_.connection_requested_ = true;
        context_.fatal_ = false;
    }
    context_.changed_.notify_all();
}
void ConnectionSupervisor::disconnect() {
    {
        std::lock_guard lock(context_.mutex_);
        context_.connection_requested_ = false;
        context_.expire_switches(true);
        context_.ready_ = false;
        context_.authenticated_ = false;
        ++context_.reconnect_generation_;
    }
    context_.changed_.notify_all();
}
std::future<Json> ConnectionSupervisor::prepare_call_switch(std::string character) {
    const auto deadline = Clock::now() + 10s;
    const auto snapshot = auth_session::capture(*context_.auth_, context_.session_);
    const auto id = wire::id();
    const Json frame = {{"protocol", "call.v1"},
                        {"type", "call.switch_prepare"},
                        {"client_request_id", id},
                        {"character_id", character}};
    auto session_lock = context_.lock_and_require_identity(snapshot);
    std::lock_guard lock(context_.mutex_);
    if (!context_.ready_ || !context_.authenticated_ || !context_.connection_snapshot_ ||
        context_.connection_snapshot_->generation != snapshot.generation)
        throw std::runtime_error("chat not ready");
    context_.expire_switches();
    if (context_.switches_.size() >= 16)
        throw std::length_error("too many pending call switches");
    auto [entry, inserted] = context_.switches_.try_emplace(id, std::promise<Json>{}, deadline);
    if (!inserted)
        throw std::runtime_error("duplicate switch id");
    try {
        auto result = entry->second.promise.get_future();
        if (!context_.send(frame))
            throw std::runtime_error("call switch send failed");
        return result;
    } catch (...) {
        context_.switches_.erase(entry);
        throw;
    }
}

} // namespace agentluo::chat::detail
