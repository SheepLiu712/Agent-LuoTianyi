#pragma once
#include "media_cache.hpp"
#include "pending_queue.hpp"
#include "sync_config.hpp"
#include <span>

namespace agentluo::sync_core {
using sync_contract::Coverage;
using sync_contract::Range;

// Owned exclusively by the serial service worker. Both live writes and pages use commit_history_page.
class HistoryStore : public PendingQueue, public MediaCache {
  public:
    SyncConfig config;
    std::string scope_, epoch_, history_user_;
    std::int64_t latest_index_{}, access_clock_{};
    std::filesystem::path media_root_;
    explicit HistoryStore(SyncConfig settings) : config(std::move(settings)) {
    }
    virtual void open_account(const AccountScope&, const std::function<std::string()>& discover) = 0;
    virtual void set_epoch(const std::string& epoch, std::int64_t latest) = 0;
    virtual Coverage coverage() = 0;
    virtual std::vector<ChatMessageItem>
    load_local_window(std::int64_t after, std::int64_t through, std::size_t count) = 0;
    virtual void commit_history_page(
        std::span<const Json> items, Range covered, std::int64_t latest, std::size_t count, std::int64_t through) = 0;
};
} // namespace agentluo::sync_core
