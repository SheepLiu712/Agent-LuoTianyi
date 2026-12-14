#include "pending_queue.hpp"

namespace agentluo::sync_core {
void PendingQueue::put_pending(PendingRequest request, const std::string& epoch) {
    if (request.epoch.empty())
        request.epoch = epoch;
    sync_budget::validate_identity(request);
    if (request.epoch != epoch || epoch.empty())
        throw std::invalid_argument("invalid pending epoch");
    const auto semantics = sync_budget::semantics_hash(request.body);
    save_pending(std::move(request), semantics);
}
void PendingQueue::reconcile_message(const Json& item, const std::string& epoch) {
    const auto id = sync_contract::optional_string(item, "client_request_id");
    if (!id.empty())
        record_receipt(id,
                       epoch,
                       {{"ok", true},
                        {"client_request_id", id},
                        {"message_uuid", item.at("uuid")},
                        {"index", item.at("index")},
                        {"history_epoch", epoch}});
}
Json PendingQueue::stale_receipt(const std::string& epoch) {
    return {{"ok", false}, {"status", "stale_epoch"}, {"history_epoch", epoch}, {"retryable", false}};
}
} // namespace agentluo::sync_core
