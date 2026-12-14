#pragma once
#include "inbound_dispatcher.hpp"

namespace agentluo::chat::detail {
class ConnectionSupervisor {
    ChatContext& context_;
    DeliveryOutbox& deliveries_;
    InboundDispatcher& inbound_;
    std::thread connection_;
    void run_connection(int& delay_seconds);
    void refresh_connection();
    void supervise();

  public:
    ConnectionSupervisor(ChatContext&, DeliveryOutbox&, InboundDispatcher&, const Json&);
    bool stop();
    void connect();
    void disconnect();
    std::future<Json> prepare_call_switch(std::string character);
};
} // namespace agentluo::chat::detail
