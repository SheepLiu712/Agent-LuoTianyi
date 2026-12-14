#pragma once
#include "chat_context.hpp"

namespace agentluo::chat::detail {
class DeliveryOutbox {
    ChatContext& context_;
    ServiceExecutor outbox_;
    std::uint64_t recovered_generation_ = UINT64_MAX;
    bool recovery_queued_{};
    int ack_timeout_ms_;
    Json outgoing_frame(const Json& frame);
    void prepare_transaction(Json& frame,
                             const std::string& id,
                             Clock::time_point& deadline,
                             const auth_session::Snapshot& snapshot);
    void publish_delivery_state(ChatMessageItem message, const std::string& status, const std::string& error = {});
    enum class WaitPhase { Connection, Receipt, Backoff };
    std::optional<Json> await_reply(AckRegistration&, const auth_session::Snapshot&, Clock::time_point, WaitPhase);

  public:
    DeliveryOutbox(ChatContext& context, const Json& config)
        : context_(context), ack_timeout_ms_(std::clamp(config.value("ack_timeout_ms", 8000), 100, 30000)) {
    }
    void stop() {
        outbox_.stop();
    }
    void queue_recovery();
    Json send_durable_request(Json, Clock::time_point, const auth_session::Snapshot&);
    ChatMessageItem outgoing_message(const std::string& id, const std::string& type, const std::string& text = {});
    std::future<Json> enqueue(std::string type, Json payload, std::string id = {});
    template <class Operation>
    std::future<Json> submit_tracked_delivery(ChatMessageItem message,
                                              Operation operation,
                                              const auth_session::Snapshot& snapshot,
                                              std::size_t retained_bytes = 0) {
        // 同步发布使界面在 ACK 或回显到达前绑定图片、语音的服务端请求标识。
        context_.validate(snapshot);
        publish_delivery_state(message, "sending");
        try {
            return outbox_.submit(
                [this, message, snapshot, operation = std::move(operation)]() mutable {
                    try {
                        if (!context_.is_current_identity(snapshot))
                            throw std::runtime_error("authentication identity changed");
                        auto result = operation();
                        context_.validate(snapshot);
                        publish_delivery_state(message, "sent");
                        return result;
                    } catch (const ProtocolError& error) {
                        if (context_.is_current_identity(snapshot))
                            publish_delivery_state(
                                message, "failed", "message send rejected (HTTP " + std::to_string(error.status) + ")");
                        throw;
                    } catch (const std::exception& error) {
                        if (context_.is_current_identity(snapshot))
                            publish_delivery_state(message, "failed", error.what());
                        throw;
                    } catch (...) {
                        if (context_.is_current_identity(snapshot))
                            publish_delivery_state(message, "failed", "unknown message send error");
                        throw;
                    }
                },
                retained_bytes + message.text.size());
        } catch (const std::exception& error) {
            if (context_.is_current_identity(snapshot))
                publish_delivery_state(message, "failed", error.what());
            throw;
        }
    }
};
} // namespace agentluo::chat::detail
