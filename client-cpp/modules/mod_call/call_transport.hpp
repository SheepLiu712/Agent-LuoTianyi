#pragma once
#include "mailbox.hpp"
#include "wire.hpp"
#include <agentluo/kernel/resource_scope.hpp>
#include <ixwebsocket/IXWebSocket.h>

namespace agentluo::call::detail {
class SocketSendError final : public std::runtime_error {
  public:
    using std::runtime_error::runtime_error;
};
class CallTransport {
    Mailbox& mailbox_;
    std::shared_ptr<auth_session::State> session_;
    ResourceIdentity identity_ = current_resource_identity();
    std::atomic<std::uint64_t> socket_generation_{};
    ix::WebSocket websocket_;
    void socket_callback(std::uint64_t generation, const ix::WebSocketMessagePtr&);

  public:
    CallTransport(Mailbox&, std::shared_ptr<auth_session::State>, const Json&);
    void start(std::uint64_t generation, const auth_session::Snapshot&);
    void stop();
    void close(bool abort = false);
    bool connected() const;
    bool has_room(std::size_t bytes) const;
    std::size_t buffered() const;
    void send_wire(const std::string& wire, bool binary = false);
};
} // namespace agentluo::call::detail
