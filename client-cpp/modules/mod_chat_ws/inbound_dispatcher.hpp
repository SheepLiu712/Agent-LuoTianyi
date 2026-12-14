#pragma once
#include "delivery_outbox.hpp"
#include "reply_streams.hpp"

namespace agentluo::chat::detail {
class InboundDispatcher {
    ChatContext& context_;
    DeliveryOutbox& deliveries_;
    ReplyStreams replies_;
    ServiceExecutor inbound_;
    struct LlmRequest {
        std::uint64_t generation{};
        Clock::time_point created = Clock::now();
    };
    std::map<std::string, LlmRequest> llm_requests_;
    void
    receive_control(const std::string& type, const Json& object, const Json& payload, std::uint64_t socket_generation);
    void
    dispatch_business_message(const std::string& type, const Json& payload, const auth_session::Snapshot& snapshot);
    void reject_oversize(std::uint64_t generation, const char* reason);

  public:
    InboundDispatcher(ChatContext& context, DeliveryOutbox& deliveries)
        : context_(context), deliveries_(deliveries), replies_(context) {
    }
    void stop() {
        inbound_.stop();
        replies_.reset_streams();
    }
    bool reset_inbound();
    void send_llm_response(const Json& payload);
    void on_websocket_message(const ix::WebSocketMessagePtr& message, std::uint64_t socket_generation);
};
} // namespace agentluo::chat::detail
