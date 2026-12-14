#include "call_transport.hpp"
#include <cstdlib>
#include <ixwebsocket/IXSocketTLSOptions.h>
namespace agentluo::call::detail {
using namespace std::chrono_literals;
CallTransport::CallTransport(Mailbox& mailbox, std::shared_ptr<auth_session::State> session, const Json& config)
    : mailbox_(mailbox), session_(std::move(session)) {
    websocket_.setMaxMessageSize(kAudioFrameBytes);
    websocket_.disablePerMessageDeflate();
    auto ca_file = config.value("ca_file", std::string{});
    if (ca_file.empty())
        if (const char* env = std::getenv("AGENTLUO_CA_FILE"))
            ca_file = env;
    if (!ca_file.empty()) {
        ix::SocketTLSOptions tls;
        tls.caFile = ca_file;
        websocket_.setTLSOptions(tls);
    }
}
void CallTransport::start(std::uint64_t generation, const auth_session::Snapshot& snapshot) {
    socket_generation_ = generation;
    websocket_.setUrl(websocket_url(snapshot.server));
    websocket_.disableAutomaticReconnection();
    const auto identity_generation = snapshot.generation;
    websocket_.setOnMessageCallback([this, generation, identity_generation](const ix::WebSocketMessagePtr& message) {
        ResourceScope scope(identity_);
        // Socket callbacks never acquire the auth barrier: stop() joins the
        // socket thread. Revoked ingress only wakes the serial consumer.
        if (generation != socket_generation_.load())
            return;
        if (identity_generation != session_->generation.load()) {

            mailbox_.tick();
            return;
        }
        socket_callback(generation, message);
    });
    websocket_.start();
}
void CallTransport::close(bool abort) {
    socket_generation_ = 0;
    if (abort)
        websocket_.close(1006);
    else
        websocket_.close();
}
void CallTransport::stop() {
    socket_generation_ = 0;
    websocket_.stop();
}
bool CallTransport::connected() const {
    return websocket_.getReadyState() == ix::ReadyState::Open;
}
std::size_t CallTransport::buffered() const {
    return websocket_.bufferedAmount();
}
bool CallTransport::has_room(std::size_t bytes) const {
    return socket_has_room(buffered(), bytes);
}
void CallTransport::send_wire(const std::string& wire, bool binary) {
    if (websocket_.getReadyState() != ix::ReadyState::Open ||
        !socket_has_room(websocket_.bufferedAmount(), wire.size()) || !websocket_.send(wire, binary).success)
        throw SocketSendError("call websocket send failed");
}
void CallTransport::socket_callback(std::uint64_t generation, const ix::WebSocketMessagePtr& message) {
    if (generation != socket_generation_.load())
        return;
    if (message->type == ix::WebSocketMessageType::Message) {
        const auto size = message->str.size();
        if (size > (message->binary ? kAudioFrameBytes : kJsonFrameBytes)) {
            mailbox_.disconnected(generation, true);
            try {
                websocket_.close(1009, "call frame too large");
            } catch (...) {
            }
            return;
        }
        if (mailbox_.network(generation, message->str, message->binary) == Mailbox::Admission::Overflow) {
            try {
                websocket_.close(1009, "call receive queue full");
            } catch (...) {
            }
        }
    } else if (message->type == ix::WebSocketMessageType::Close || message->type == ix::WebSocketMessageType::Error)
        mailbox_.disconnected(generation);
}

} // namespace agentluo::call::detail
