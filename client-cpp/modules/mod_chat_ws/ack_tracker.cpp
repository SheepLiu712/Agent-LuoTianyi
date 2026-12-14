#include "ack_tracker.hpp"
#include <utility>
namespace agentluo::chat::detail {

AckRegistration::AckRegistration(AckTracker& tracker,
                                 std::mutex& mutex,
                                 const std::string& id,
                                 std::uint64_t generation)
    : tracker_(tracker), mutex_(mutex) {
    std::lock_guard lock(mutex_);
    auto [entry, inserted] = tracker_.entries_.try_emplace(id, generation, std::nullopt);
    if (!inserted)
        throw std::logic_error("duplicate active chat request");
    entry_ = entry;
}
AckRegistration::~AckRegistration() {
    std::lock_guard lock(mutex_);
    tracker_.entries_.erase(entry_);
}
bool AckRegistration::ready() const {
    return entry_->second.reply.has_value();
}
void AckRegistration::begin_attempt() {
    entry_->second.waiting_for_reply = true;
}
std::optional<Json> AckRegistration::take() {
    entry_->second.waiting_for_reply = false;
    return std::exchange(entry_->second.reply, std::nullopt);
}
bool AckTracker::accept(const std::string& id, std::uint64_t generation, const Json& reply) {
    auto entry = entries_.find(id);
    if (entry == entries_.end() || entry->second.generation != generation || !reply.contains("ok") ||
        !reply["ok"].is_boolean() || (reply.contains("retryable") && !reply["retryable"].is_boolean()))
        return false;
    auto& request = entry->second;
    // Only a transmitted attempt can consume a retryable NACK. Terminal receipts
    // also apply during backoff, where duplicate NACKs must not spend retries.
    if (!reply.at("ok").get<bool>() && reply.value("retryable", false) && !request.waiting_for_reply)
        return false;
    if (request.reply && (request.reply->at("ok").get<bool>() || !request.reply->value("retryable", false)))
        return false;
    request.reply = reply;
    return true;
}

} // namespace agentluo::chat::detail
