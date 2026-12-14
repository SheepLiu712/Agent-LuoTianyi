#include "ordered_uplink.hpp"

namespace agentluo::call::detail {
using namespace std::chrono_literals;
void OrderedUplink::reset() {
    last_client_seq_ = client_ack_sequence_ = 0;
    outbox_.clear();
    outbox_bytes_ = 0;
    begin_connection(false);
}
void OrderedUplink::begin_connection(bool resume) {
    replay_barrier_ = resume;
    replay_next_.reset();
    next_unsent_seq_.reset();
    ack_pending_ = false;
}
void OrderedUplink::retain_unacknowledged_frame(std::uint32_t sequence, bool binary, std::string wire) {
    if (outbox_.size() >= kReplayFrameCount || outbox_bytes_ + wire.size() > kReplayBufferBytes)
        throw std::length_error("call uplink replay buffer full");
    outbox_bytes_ += wire.size();
    outbox_.emplace(sequence, SentFrame{binary, std::move(wire)});
}
void OrderedUplink::acknowledge(std::uint32_t cursor) {
    if (cursor < client_ack_sequence_ || cursor > last_client_seq_)
        throw std::invalid_argument("invalid client ACK cursor");
    client_ack_sequence_ = cursor;
    for (auto iterator = outbox_.begin(); iterator != outbox_.end() && iterator->first <= cursor;) {
        outbox_bytes_ -= iterator->second.wire_.size();
        iterator = outbox_.erase(iterator);
    }
}
void OrderedUplink::transmit_ordered(std::uint32_t sequence) {
    const auto& sent = outbox_.at(sequence);
    if (next_unsent_seq_ || replay_barrier_)
        return;
    if (!transport_.has_room(sent.wire_.size())) {
        // 只在原重放箱保留一份；传输背压不生成额外的无界发送队列。
        next_unsent_seq_ = sequence;
        return;
    }
    transport_.send_wire(sent.wire_, sent.binary_);
}
void OrderedUplink::pump_uplink() {

    if (!next_unsent_seq_)
        return;
    std::size_t batch_bytes{};
    for (auto iterator = outbox_.lower_bound(*next_unsent_seq_); iterator != outbox_.end(); ++iterator) {
        if (!transport_.has_room(iterator->second.wire_.size()) ||
            !socket_has_room(batch_bytes, iterator->second.wire_.size())) {
            next_unsent_seq_ = iterator->first;
            return;
        }
        transport_.send_wire(iterator->second.wire_, iterator->second.binary_);
        batch_bytes += iterator->second.wire_.size() + 14;
    }
    next_unsent_seq_.reset();
}
void OrderedUplink::send_sequenced_control(Json value, const std::string& call_id_) {

    if (last_client_seq_ == std::numeric_limits<std::uint32_t>::max())
        throw std::overflow_error("call client sequence exhausted");
    value["protocol"] = "call.v1";
    value["seq"] = ++last_client_seq_;
    if (!call_id_.empty())
        value["call_id"] = call_id_;
    auto wire = value.dump();
    retain_unacknowledged_frame(last_client_seq_, false, std::move(wire));
    transmit_ordered(last_client_seq_);
}
void OrderedUplink::ack(const std::string& call_id_, std::uint64_t server_contiguous_seq_) {

    const auto wire =
        Json{{"protocol", "call.v1"}, {"type", "ack"}, {"call_id", call_id_}, {"ack_seq", server_contiguous_seq_}}
            .dump();
    if (!transport_.has_room(wire.size())) {
        // ACK 游标单调递增，仅合并尚未送出的最新游标。
        ack_pending_ = true;
        return;
    }
    transport_.send_wire(wire);
    ack_pending_ = false;
}
void OrderedUplink::send_pcm(std::vector<std::byte> pcm) {
    if (last_client_seq_ == UINT32_MAX)
        throw std::overflow_error("call client sequence exhausted");
    CallAudioFrame audio_frame;
    audio_frame.seq = ++last_client_seq_;
    audio_frame.pcm = std::move(pcm);
    auto wire = CallAudioFrameCodec::encode(audio_frame);
    auto bytes = std::string(reinterpret_cast<const char*>(wire.data()), wire.size());
    retain_unacknowledged_frame(audio_frame.seq, true, std::move(bytes));
    transmit_ordered(audio_frame.seq);
}
void OrderedUplink::resend(std::uint32_t sequence) {
    const auto iterator = outbox_.find(sequence);
    if (iterator == outbox_.end())
        throw std::runtime_error("uplink replay unavailable");
    if (replay_barrier_) {
        if (replay_next_)
            replay_next_ = std::min(*replay_next_, iterator->first - 1);
        return;
    }
    if (transport_.has_room(iterator->second.wire_.size()))
        transport_.send_wire(iterator->second.wire_, iterator->second.binary_);
    else
        next_unsent_seq_ = next_unsent_seq_ ? std::min(*next_unsent_seq_, iterator->first) : iterator->first;
    return;
}
void OrderedUplink::begin_replay(std::uint32_t cursor) {
    if (!transport_.connected())
        throw SocketSendError("resume transport closed before drain");
    acknowledge(cursor);
    next_unsent_seq_.reset();
    replay_next_ = client_ack_sequence_;
}

bool OrderedUplink::pump_replay() {
    if (!replay_next_)
        return false;
    {

        if (!transport_.connected())
            throw SocketSendError("resume transport closed before drain");
        std::size_t batch_bytes{};
        // 回放按传输排空进度推进，不将整个重放箱再复制进 IX 的发送向量。
        for (auto iterator = outbox_.upper_bound(*replay_next_); iterator != outbox_.end(); ++iterator) {
            if (!transport_.has_room(iterator->second.wire_.size()) ||
                !socket_has_room(batch_bytes, iterator->second.wire_.size()))
                return false;
            transport_.send_wire(iterator->second.wire_, iterator->second.binary_);
            replay_next_ = iterator->first;
            batch_bytes += iterator->second.wire_.size() + 14;
        }
        if (transport_.buffered())
            return false;
        replay_barrier_ = false;
    }
    replay_next_.reset();
    return true;
}

} // namespace agentluo::call::detail
