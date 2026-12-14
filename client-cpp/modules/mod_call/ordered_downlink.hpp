#pragma once
#include "wire.hpp"
#include <agentluo/contracts/call_audio_frame.hpp>
#include <map>
#include <set>
#include <variant>

namespace agentluo::call::detail {
using InboundPacket = std::variant<Json, CallAudioFrame>;
class OrderedDownlink {
    struct Pending {
        InboundPacket packet;
        std::size_t cost;
    };
    static constexpr std::size_t kReorderBytes = 2 * 1024 * 1024;
    std::size_t pending_bytes_{};
    std::map<std::uint32_t, Pending> pending_;
    std::vector<std::pair<std::uint32_t, std::uint32_t>> retired_;
    std::set<std::uint32_t> processed_stop_sequences_;
    std::uint32_t server_contiguous_seq_{};
    bool retired(std::uint32_t sequence) const;
    void retire(std::uint32_t from, std::uint32_t through);

  public:
    void reset();
    std::uint32_t cursor() const {
        return server_contiguous_seq_;
    }
    bool has_gap() const {
        return !pending_.empty();
    }
    bool duplicate(std::uint32_t sequence) const;
    bool process_stop(const Json& value);
    void enqueue(std::uint32_t sequence, InboundPacket packet);
    std::optional<InboundPacket> take_contiguous();
};
} // namespace agentluo::call::detail
