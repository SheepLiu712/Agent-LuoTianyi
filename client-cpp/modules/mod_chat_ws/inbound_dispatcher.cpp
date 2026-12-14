#include "inbound_dispatcher.hpp"
namespace agentluo::chat::detail {
using namespace std::chrono_literals;
void InboundDispatcher::receive_control(const std::string& type,
                                        const Json& object,
                                        const Json& payload,
                                        std::uint64_t socket_generation) {
    if (type == "system_ready") {
        context_.authenticate(socket_generation);
    } else if (type == "auth_ok") {
        auto session_lock = context_.lock_and_require_identity(context_.connection_snapshot());
        std::lock_guard lock(context_.mutex_);
        if (!context_.active_socket(socket_generation) || !context_.authentication_sent_)
            return;
        context_.authenticated_ = true;
    } else if (type == "chat.ready") {
        {
            auto session_lock = context_.lock_and_require_identity(context_.connection_snapshot());
            std::lock_guard lock(context_.mutex_);
            if (!context_.active_socket(socket_generation) || !context_.authenticated_)
                return;
            context_.ready_ = true;
            context_.refresh_attempted_ = false;
            context_.last_pong_ = Clock::now();
        }
        context_.changed_.notify_all();
        context_.state("chat.ready");
        deliveries_.queue_recovery();
    } else if (type == "auth_error") {
        {
            auto session_lock = context_.lock_and_require_identity(context_.connection_snapshot());
            std::lock_guard lock(context_.mutex_);
            if (!context_.active_socket(socket_generation) || !context_.authentication_sent_)
                return;
            context_.ready_ = false;
            context_.authenticated_ = false;
            context_.refresh_requested_ = true;
        }
        context_.changed_.notify_all();
        context_.websocket_.close();
    } else if (type == "hb_pong") {
        auto session_lock = context_.lock_and_require_identity(context_.connection_snapshot());
        std::lock_guard lock(context_.mutex_);
        if (!context_.active_socket(socket_generation))
            return;
        auto id = payload.value("ping_id", std::uint64_t{});
        if (id > context_.pong_id_ && id <= context_.ping_id_) {
            context_.pong_id_ = id;
            context_.last_pong_ = Clock::now();
        }
    } else if (type == "server_ack") {
        const auto id = object.value("reply_to", "");
        bool accepted;
        {
            auto session_lock = context_.lock_and_require_identity(context_.connection_snapshot());
            std::lock_guard lock(context_.mutex_);
            if (!context_.active_socket(socket_generation))
                return;
            accepted = context_.acknowledgements_.accept(id, context_.connection_snapshot_->generation, payload);
        }
        if (accepted)
            context_.changed_.notify_all();
        context_.events_.publish(ServerAckEvent{id, payload});
    } else if (type == "call.switch_ready") {
        {
            auto session_lock = context_.lock_and_require_identity(context_.connection_snapshot());
            std::lock_guard lock(context_.mutex_);
            if (!context_.active_socket(socket_generation))
                return;
            auto request = context_.switches_.find(object.value("client_request_id", ""));
            if (request != context_.switches_.end() && Clock::now() < request->second.deadline) {
                request->second.promise.set_value(object);
                context_.switches_.erase(request);
            }
        }
        context_.changed_.notify_all();
    } else {
        // 磁盘、网络同步与音频解码交给入站执行器，避免阻塞套接字回调和 ACK 交付。
        const auto snapshot = context_.connection_snapshot();
        const auto retained_bytes = estimate_retained_json_bytes(payload, context_.working_memory_.limit() / 4);
        memory::Reservation allocation(context_.working_memory_, retained_bytes * 4 + 1024);
        inbound_.submit(
            [this, allocation = std::move(allocation), type, payload, snapshot, socket_generation] {
                try {
                    {
                        std::lock_guard lock(context_.mutex_);
                        if (!context_.active_socket(socket_generation) || !context_.ready_ || !context_.authenticated_)
                            return;
                    }
                    context_.validate(snapshot);
                    dispatch_business_message(type, payload, snapshot);
                } catch (const std::exception& error) {
                    if (context_.is_current_identity(snapshot))
                        context_.alert("CHAT_DOWNSTREAM", error.what());
                }
            },
            retained_bytes);
    }
}
void InboundDispatcher::on_websocket_message(const ix::WebSocketMessagePtr& message, std::uint64_t socket_generation) {
    ResourceScope scope(context_.identity_);
    try {
        {
            std::lock_guard lock(context_.mutex_);
            if (!context_.active_socket(socket_generation))
                return;
        }
        if (message->type == ix::WebSocketMessageType::Close || message->type == ix::WebSocketMessageType::Error) {
            {
                std::lock_guard lock(context_.mutex_);
                if (!context_.active_socket(socket_generation))
                    return;
                context_.transport_lost_ = true;
                context_.ready_ = false;
                context_.authentication_sent_ = false;
                context_.authenticated_ = false;
            }
            context_.changed_.notify_all();
            if (message->type == ix::WebSocketMessageType::Error)
                context_.alert("CHAT_WS", message->errorInfo.reason);
            return;
        }
        if (message->type != ix::WebSocketMessageType::Message || message->binary)
            return;
        memory::Reservation parsing(context_.working_memory_, 1024);
        Json object = Json::parse(message->str, [&parsing](int depth, Json::parse_event_t, Json& value) {
            if (depth > 32)
                throw std::length_error("chat JSON nesting limit exceeded");
            // SAX 回调逐节点收费；小整数/空对象洪泛不能绕过原始帧字节上限。
            parsing.extend(256 + (value.is_string() ? value.get_ref<const std::string&>().capacity() + 64 : 0));
            return true;
        });
        const std::string type = object.value("type", "");
        const Json empty_payload = Json::object();
        const auto payload_iterator = object.find("payload");
        const auto& payload = payload_iterator == object.end() ? empty_payload : *payload_iterator;
        if (type != "system_ready" && type != "auth_ok" && type != "auth_error" && type != "chat.ready") {
            std::lock_guard lock(context_.mutex_);
            if (!context_.active_socket(socket_generation) || !context_.ready_ || !context_.authenticated_)
                return;
        }
        receive_control(type, object, payload, socket_generation);
    } catch (const std::length_error& error) {
        reject_oversize(socket_generation, error.what());
    } catch (const std::bad_alloc&) {
        reject_oversize(socket_generation, "chat receive allocation failed");
    } catch (const std::exception& error) {
        context_.alert("CHAT_PROTOCOL", error.what());
    } catch (...) {
        context_.alert("CHAT_PROTOCOL", "unknown websocket callback failure");
    }
}
void InboundDispatcher::reject_oversize(std::uint64_t generation, const char* reason) {
    {
        std::lock_guard lock(context_.mutex_);
        if (generation != context_.socket_generation_)
            return;
        context_.transport_lost_ = true;
        context_.ready_ = context_.authenticated_ = false;
    }
    context_.changed_.notify_all();
    try {
        context_.websocket_.close(1009, "chat receive budget exceeded");
    } catch (...) {
    }
    context_.alert("CHAT_PROTOCOL", reason);
}
bool InboundDispatcher::reset_inbound() {
    bool reported{};
    for (;;) {
        {
            std::lock_guard lock(context_.mutex_);
            if (context_.stopped_)
                return false;
        }
        try {
            // 旧传输已 join；排空之后执行清理，完成屏障前不启动下一代 socket。
            auto reset = inbound_.submit([this] {
                replies_.reset_streams();
            });
            reset.get();
            return true;
        } catch (const std::exception& error) {
            if (!std::exchange(reported, true))
                context_.alert("CHAT_CLEANUP", error.what());
        } catch (...) {
            if (!std::exchange(reported, true))
                context_.alert("CHAT_CLEANUP", "inbound cleanup failed");
        }
        // 队列满只推迟清理，不从监督线程抛出；stop 可以中断等待。
        std::unique_lock lock(context_.mutex_);
        context_.changed_.wait_for(lock, 10ms, [this] {
            return context_.stopped_;
        });
        if (context_.stopped_)
            return false;
    }
}
void InboundDispatcher::dispatch_business_message(const std::string& type,
                                                  const Json& payload,
                                                  const auth_session::Snapshot& snapshot) {
    if (type == "llm_request") {
        const auto id = payload.at("request_id").get<std::string>();
        {
            auto session_lock = context_.lock_and_require_identity(snapshot);
            std::lock_guard lock(context_.mutex_);
            std::erase_if(llm_requests_, [](const auto& request) {
                return Clock::now() - request.second.created > wire::kMessageLifetime;
            });
            if (id.empty() || (!llm_requests_.contains(id) && llm_requests_.size() >= 1024))
                throw std::runtime_error("too many client LLM requests");
            if (const auto old = llm_requests_.find(id);
                old != llm_requests_.end() && old->second.generation != snapshot.generation)
                throw std::runtime_error("client LLM request identity conflict");
            llm_requests_.insert_or_assign(id, LlmRequest{snapshot.generation});
        }
        context_.events_.publish(ClientLlmRequestEvent{payload});
    } else if (type == "llm_cancel") {
        context_.events_.publish(ClientLlmCancelEvent{payload});
    } else if (type == "message.committed") {
        context_.update_epoch(payload, snapshot);
        auto message_item = wire::item(payload.at("item"), payload.at("history_epoch"));
        context_.sync_for(snapshot, [&] {
            return context_.sync_->apply_committed_message(
                message_item.history_epoch, payload.value("latest_index", message_item.chat_index), message_item);
        });
        context_.events_.publish(ChatMessageReceivedEvent{std::move(message_item), true});
    } else if (type == "history.changed") {
        context_.update_epoch(context_.sync_for(snapshot,
                                                [&] {
                                                    return context_.sync_->synchronize();
                                                }),
                              snapshot);
    } else if (type == "agent_state_changed") {
        context_.events_.publish(AgentStateEvent{wire::text(payload, "state")});
    } else if (type == "agent_message") {
        replies_.receive_stream(payload, snapshot);
    }
}
void InboundDispatcher::send_llm_response(const Json& payload) {
    // 提供方回复单独发送，不能排在用户消息的 ACK 等待之后。
    const auto id = payload.at("request_id").get<std::string>();
    auth_session::Snapshot snapshot;
    {
        std::lock_guard lock(context_.mutex_);
        const auto request = llm_requests_.find(id);
        if (request == llm_requests_.end() || request->second.generation != context_.session_->generation ||
            !context_.connection_snapshot_ || context_.connection_snapshot_->generation != request->second.generation)
            throw std::runtime_error("unknown client LLM request");
        snapshot = *context_.connection_snapshot_;
    }
    if (!context_.send_for({{"type", "llm_response"}, {"payload", payload}}, snapshot))
        throw std::runtime_error("LLM response send failed");
    if (payload.value("done", false)) {
        auto session_lock = context_.lock_and_require_identity(snapshot);
        std::lock_guard lock(context_.mutex_);
        llm_requests_.erase(id);
    }
}

} // namespace agentluo::chat::detail
