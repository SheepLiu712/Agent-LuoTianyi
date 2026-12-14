#pragma once
#include <agentluo/contracts/json.hpp>
#include <agentluo/contracts/message.hpp>
#include <agentluo/contracts/system.hpp>
#include <cstddef>
#include <future>
#include <string>
#include <vector>

namespace agentluo {
struct ChatMessageReceivedEvent {
    static constexpr const char* kEventId = "agentluo.chat_message_received.v1";
    ChatMessageItem message;
    bool is_final_package{false};
};

class IChatService {
  public:
    static constexpr const char* kServiceId = "agentluo.chat.v1";
    virtual ~IChatService() = default;
    virtual void connect() = 0;
    virtual void disconnect() = 0;
    virtual bool chat_ready() const = 0;
    virtual std::future<Json> send_text(std::string text, std::string client_msg_id = {}, bool is_proactive = false) = 0;
    virtual std::future<Json> send_image(std::vector<std::byte> bytes, std::string mime_type) = 0;
    virtual std::future<Json> send_image(Json payload, std::string client_msg_id) = 0;
    virtual void send_touch(std::string touch_area) = 0;
    virtual void send_typing(std::size_t text_length) = 0;
    virtual std::future<Json> send_voice(Json payload, std::string client_msg_id) = 0;
    virtual std::future<Json> send_voice_pcm(std::vector<std::byte> pcm_s16le, int sample_rate) = 0;
    virtual std::future<Json> prepare_call_switch(std::string character_id) = 0;
    // 立即返回且不持久化的响应：入站事件线程不等待 outbox/ACK。
    virtual void send_llm_response(const Json& payload) = 0;
};
}
