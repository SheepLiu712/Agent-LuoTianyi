#pragma once
#include "history_store.hpp"

namespace agentluo::sync_core {
void validate_media_key(const std::string& uuid, const std::string& purpose);
std::string media_filename(const HistoryStore& store,
                           const std::string& uuid,
                           const std::string& purpose,
                           const std::string& extension);
void set_cache_quota(HistoryStore& store, std::uint64_t mib);
void prune_media(MediaCache& cache, const std::string& scope);
} // namespace agentluo::sync_core
