#pragma once
#include "call_transport.hpp"
#include <agentluo/contracts/call_audio_frame.hpp>
#include <map>

namespace agentluo::call::detail {
class OrderedUplink {
    CallTransport& transport_;
    std::uint32_t last_client_seq_{};
    std::uint32_t client_ack_sequence_{};
    struct SentFrame {
        bool binary_;
        std::string wire_;
    };
    std::map<std::uint32_t, SentFrame> outbox_;
    std::size_t outbox_bytes_{};
    std::optional<std::uint32_t> next_unsent_seq_;
    bool replay_barrier_{};
    bool ack_pending_{};
    std::optional<std::uint32_t> replay_next_;
    void retain_unacknowledged_frame(std::uint32_t sequence, bool binary, std::string wire);
    void transmit_ordered(std::uint32_t sequence);

  public:
    explicit OrderedUplink(CallTransport& transport) : transport_(transport) {
    }
    void reset();
    void begin_connection(bool resume);
    void acknowledge(std::uint32_t cursor);
    void resend(std::uint32_t sequence);
    void pump_uplink();
    void send_sequenced_control(Json value, const std::string& call_id_);
    void send_pcm(std::vector<std::byte> pcm);
    void ack(const std::string& call_id_, std::uint64_t server_contiguous_seq_);
    bool ack_pending() const {
        return ack_pending_;
    }
    void begin_replay(std::uint32_t cursor);
    bool replaying() const {
        return replay_next_.has_value();
    }
    bool pump_replay();
};
} // namespace agentluo::call::detail
