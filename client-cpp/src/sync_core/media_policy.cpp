#include "media_policy.hpp"

namespace agentluo::sync_core {
void validate_media_key(const std::string& uuid, const std::string& purpose) {
    if (uuid.empty() || uuid.size() > 256 || !sync_contract::media_purpose(purpose))
        throw std::invalid_argument("invalid media identity or purpose");
}
std::string media_filename(const HistoryStore& store,
                           const std::string& uuid,
                           const std::string& purpose,
                           const std::string& extension) {
    validate_media_key(uuid, purpose);
    if (extension.size() > 16 ||
        extension.find_first_not_of(".abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789") !=
            std::string::npos)
        throw std::invalid_argument("invalid media extension");
    auto name = storage::hash(Json::array({store.scope_, uuid, purpose, store.epoch_}).dump());
    if (!extension.empty() && extension.front() != '.')
        name += '.';
    return (store.media_root_ / (name + extension)).string();
}
void set_cache_quota(HistoryStore& store, std::uint64_t mib) {
    if (mib > store.config.max_quota_mib)
        throw std::invalid_argument("quota overflow");
    store.config.quota_bytes = mib * sync_wire::kBytesPerMib;
    store.evict();
}
void prune_media(MediaCache& cache, const std::string& scope) {
    if (scope != "all" && scope != "image" && scope != "user_audio")
        throw std::invalid_argument("assistant_tts is protected; invalid prune scope");
    cache.prune_cache(scope);
}
} // namespace agentluo::sync_core
