#include "store.hpp"
namespace agentluo::sync_core::memory {
void Store::trim_confirmed() {
    std::size_t count{}, bytes{};
    for (const auto& request : pending_)
        if (!request.receipt.is_null()) {
            ++count;
            bytes += sync_budget::request_bytes(request);
        }
    for (auto iterator = pending_.begin(); iterator != pending_.end() && (count > config.limits.confirmed_count ||
                                                                          bytes > config.limits.confirmed_bytes);) {
        if (iterator->receipt.is_null()) {
            ++iterator;
            continue;
        }
        --count;
        bytes -= sync_budget::request_bytes(*iterator);
        confirmed_semantics_.erase(iterator->request_id);
        iterator = pending_.erase(iterator);
    }
}
void Store::remember_confirmed(const PendingRequest& request, const std::string& semantics) {
    const auto key = storage::hash(request.request_id);
    if (!tombstones_.contains(key))
        tombstone_order_.push_back(key);
    tombstones_[key] = {storage::hash(request.epoch), semantics};
    while (tombstone_order_.size() > kTombstoneLimit) {
        tombstones_.erase(tombstone_order_.front());
        tombstone_order_.pop_front();
    }
}
void Store::save_pending(PendingRequest request, const std::string& semantics) {
    for (const auto& old : pending_)
        if (old.request_id == request.request_id) {
            const auto confirmed = confirmed_semantics_.find(old.request_id);
            const bool same = confirmed == confirmed_semantics_.end()
                                  ? sync_budget::semantics_hash(old.body) == semantics
                                  : confirmed->second == semantics;
            if (old.epoch != request.epoch || !same)
                throw std::invalid_argument("pending request identity conflict");
            return;
        }
    if (const auto old = tombstones_.find(storage::hash(request.request_id)); old != tombstones_.end()) {
        if (old->second.epoch_hash != storage::hash(request.epoch) || old->second.semantics_hash != semantics)
            throw std::invalid_argument("pending request identity conflict");
        return;
    }
    if (!request.receipt.is_null()) {
        confirmed_semantics_[request.request_id] = semantics;
        remember_confirmed(request, semantics);
        request.body = nullptr;
    } else {
        std::size_t bytes{}, count{};
        for (const auto& pending : pending_)
            if (pending.receipt.is_null()) {
                bytes += sync_budget::request_bytes(pending);
                ++count;
            }
        const auto next_bytes = sync_budget::request_bytes(request);
        if (count >= config.limits.pending_count || next_bytes > config.limits.pending_bytes ||
            bytes > config.limits.pending_bytes - next_bytes)
            throw std::length_error("MEMORY_BUDGET_EXCEEDED: pending requests");
    }
    pending_.push_back(std::move(request));
    trim_confirmed();
}
void Store::record_receipt(const std::string& id, const std::string& epoch, const Json& receipt) {
    for (auto& pending : pending_)
        if (pending.request_id == id && pending.epoch == epoch) {
            if (!pending.receipt.is_null())
                return; // 重复确认保留首次回执，不能改写幂等结果。
            if (receipt.is_null())
                throw std::invalid_argument("pending receipt must not be null");
            confirmed_semantics_[id] = sync_budget::semantics_hash(pending.body);
            remember_confirmed(pending, confirmed_semantics_.at(id));
            pending.receipt = receipt;
            pending.body = nullptr; // 仅保留语义摘要和回执，立即释放图片、语音的大正文。
            break;
        }
}
void Store::confirm_pending(const std::string& id, const Json& receipt) {
    record_receipt(id, epoch_, receipt);
    trim_confirmed();
}
std::vector<PendingRequest> Store::list_pending(std::size_t bytes, const Reserve& reserve) {
    for (const auto& request : pending_)
        bytes += sync_budget::request_bytes(request) + sizeof(PendingRequest);
    reserve(bytes);
    return pending_;
}
void Store::remove_pending(const std::string& id) {
    confirmed_semantics_.erase(id);
    const auto key = storage::hash(id);
    tombstones_.erase(key);
    std::erase(tombstone_order_, key);
    std::erase_if(pending_, [&](const auto& pending) {
        return pending.request_id == id;
    });
}

} // namespace agentluo::sync_core::memory
