#pragma once
#include "capture_ingress.hpp"
#include "ordered_downlink.hpp"
#include "ordered_uplink.hpp"
#include "playback_streams.hpp"
#include <agentluo/contracts/call.hpp>
#include <agentluo/kernel/module.hpp>
#include <agentluo/support/async_service.hpp>

namespace agentluo::call::detail {
using Clock = std::chrono::steady_clock;
// Only consume() mutates call state. The watchdog can revoke the bound capture
// and close the transport while the consumer is in a synchronous subscriber.
class CallSession : public std::enable_shared_from_this<CallSession> {
    ServiceRegistry& services_;
    EventBus& events_;
    std::shared_ptr<IAuthService> auth_;
    std::shared_ptr<auth_session::State> session_;
    // session_->mutex protects the binding. Normal refresh keeps its generation.
    std::optional<auth_session::Snapshot> call_identity_;
    std::atomic<std::uint64_t> bound_generation_{};
    std::atomic<bool> bound_{};
    bool revoked_{};
    std::shared_ptr<IAudioService> audio_;
    Mailbox mailbox_;
    mutable std::mutex state_mutex_;
    CallState state_;
    CallTransport transport_;
    OrderedUplink uplink_;
    OrderedDownlink downlink_;
    std::shared_ptr<CaptureIngress> capture_;
    PlaybackStreams playback_;
    void clear_session();
    std::string call_id_;
    std::atomic<bool> stopped_{};
    std::uint64_t connection_{};
    bool switching_{}, authentication_sent_{};
    std::stop_source switch_cancel_;
    ServiceExecutor worker_;
    std::string character_{"luotianyi"};
    bool resume_{}, authenticated_{}, ending_{};
    Json resumed_state_;
    Clock::time_point deadline_{};
    Clock::time_point reconnect_at_{};
    unsigned reconnect_attempts_{};
    int timeout_ms_, hangup_timeout_ms_;
    auto lock_and_require_identity() const {
        std::unique_lock lock(session_->mutex);
        if (!call_identity_)
            throw std::runtime_error("call has no authenticated identity");
        auth_session::require(*auth_, *session_, *call_identity_);
        return lock;
    }
    bool identity_changed() const {
        std::unique_lock lock(session_->mutex);
        return call_identity_ && !auth_session::matches(*auth_, *session_, *call_identity_);
    }
    void alert(const std::string&) noexcept;
    void publish(CallState::Status,
                 std::string,
                 const Json& data = Json::object(),
                 std::string reason = {},
                 std::optional<std::uint32_t> final_cursor = {});
    void terminate_session(const std::string&, const Json& data = Json::object());
    void end_identity();
    void send(const Json&);
    void send_sequenced_control(Json);
    void ack();
    void start_uplink_capture();
    void drain_capture();
    void confirm_rendered_stream(std::uint32_t);
    void apply_contiguous_packet(const InboundPacket&);
    void receive_ordered(std::uint32_t, InboundPacket);
    bool receive_handshake(const std::string&);
    void receive_resumed(Json);
    void pump_replay();
    void receive(std::string, bool);
    void reconnect(bool overflow = false);
    void timer_tick();
    void open(bool);
    void local_control(Mailbox::Action, bool);
    void begin_call(std::string, const auth_session::Snapshot&, Clock::time_point);
    void request_resume(const std::string&);
    void request_hangup(const std::string&);
    void dispatch(Mailbox::Work);
    void consume();
    void emergency_finish() noexcept;

  public:
    CallSession(ServiceRegistry&, EventBus&, const Json&);
    void start();
    void request_stop();
    void stop();
    void supervise();
    CallState state() const;
    void start_call(std::string);
    void resume_call(std::string);
    void hangup(std::string);
    void control(const CallControlEvent&);
    void playback_outcome(const AudioPlaybackStateEvent&);
};
} // namespace agentluo::call::detail
