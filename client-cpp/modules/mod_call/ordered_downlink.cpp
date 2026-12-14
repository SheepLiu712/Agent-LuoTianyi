#include "ordered_downlink.hpp"
#include <agentluo/support/json_budget.hpp>
namespace agentluo::call::detail {
using namespace std::chrono_literals;
bool OrderedDownlink::retired(std::uint32_t sequence) const {
    for (auto [from, through] : retired_)
        if (sequence >= from && sequence <= through)
            return true;
    return false;
}
void OrderedDownlink::retire(std::uint32_t from, std::uint32_t through) {
    if (!from || through < from)
        throw std::invalid_argument("invalid retirement interval");
    retired_.emplace_back(from, through);
    std::sort(retired_.begin(), retired_.end());
    std::vector<std::pair<std::uint32_t, std::uint32_t>> merged;
    for (auto range : retired_) {
        if (!merged.empty() &&
            static_cast<std::uint64_t>(range.first) <= static_cast<std::uint64_t>(merged.back().second) + 1)
            merged.back().second = std::max(merged.back().second, range.second);
        else
            merged.push_back(range);
    }
    retired_ = std::move(merged);
    if (retired_.size() > 1024)
        throw std::length_error("too many retirement intervals");
    std::erase_if(pending_, [&](const auto& entry) {
        if (!retired(entry.first))
            return false;
        pending_bytes_ -= entry.second.cost;
        return true;
    });
}
void OrderedDownlink::reset() {
    server_contiguous_seq_ = 0;
    pending_bytes_ = 0;
    pending_.clear();
    retired_.clear();
    processed_stop_sequences_.clear();
}
bool OrderedDownlink::duplicate(std::uint32_t sequence) const {
    return sequence <= server_contiguous_seq_ || retired(sequence) || pending_.contains(sequence);
}
bool OrderedDownlink::process_stop(const Json& value) {
    const auto stop = number(value.at("seq"));
    if (processed_stop_sequences_.contains(stop))
        return false;
    const auto range = value.at("retire_server_seq");
    const auto from = number(range.at("from")), through = number(range.at("through"));
    if (through >= stop)
        throw std::invalid_argument("retirement includes stop/future frame");
    processed_stop_sequences_.insert(stop);
    retire(from, through);
    return true;
}
void OrderedDownlink::enqueue(std::uint32_t sequence, InboundPacket packet) {
    if (duplicate(sequence))
        return;
    const auto* json = std::get_if<Json>(&packet);
    const auto cost = sizeof(Pending) + (json ? estimate_json_bytes(*json, kReorderBytes)
                                              : std::get<CallAudioFrame>(packet).pcm.capacity());
    if (sequence != server_contiguous_seq_ + 1 &&
        (pending_.size() >= kReorderFrameCount || cost > kReorderBytes - pending_bytes_))
        throw std::length_error("call reorder window exceeded");
    pending_.try_emplace(sequence, std::move(packet), cost);
    pending_bytes_ += cost;
}
std::optional<InboundPacket> OrderedDownlink::take_contiguous() {
    for (auto [from, through] : retired_)
        if (server_contiguous_seq_ < through && server_contiguous_seq_ + 1 >= from)
            server_contiguous_seq_ = through;
    std::erase_if(retired_, [this](const auto& interval) {
        return interval.second <= server_contiguous_seq_;
    });
    auto next = pending_.find(server_contiguous_seq_ + 1);
    if (next == pending_.end())
        return {};
    ++server_contiguous_seq_;
    std::erase_if(processed_stop_sequences_, [this](auto seq) {
        return seq <= server_contiguous_seq_;
    });
    pending_bytes_ -= next->second.cost;
    auto packet = std::move(next->second.packet);
    pending_.erase(next);
    return packet;
}

} // namespace agentluo::call::detail
