#pragma once
#include "connection_supervisor.hpp"

namespace agentluo::chat::detail {
class ChatService final : public IChatService {
    ChatContext context_;
    DeliveryOutbox deliveries_;
    InboundDispatcher inbound_;
    ConnectionSupervisor connection_;
    Clock::time_point typing_at_{};
    void transient(std::string type, Json payload);

  public:
    ChatService(ServiceRegistry&, EventBus&, const Json&);
    ~ChatService() override;
    void start(bool auto_connect);
    void stop();
    void connect() override;
    void disconnect() override;
    bool chat_ready() const override;
    void send_llm_response(const Json& payload) override;
    std::future<Json> send_text(std::string text, std::string id, bool proactive = false) override;
    std::future<Json> send_image(std::vector<std::byte> bytes, std::string mime) override;
    std::future<Json> send_image(Json payload, std::string id) override;
    void send_touch(std::string area) override;
    void send_typing(std::size_t length) override;
    std::future<Json> send_voice(Json payload, std::string id) override;
    std::future<Json> send_voice_pcm(std::vector<std::byte> pcm, int sample_rate_hz) override;
    std::future<Json> prepare_call_switch(std::string character) override;
};
} // namespace agentluo::chat::detail
