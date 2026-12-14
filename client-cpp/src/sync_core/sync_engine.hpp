#pragma once
#include "history_store.hpp"
#include <agentluo/kernel/event_bus.hpp>

namespace agentluo::sync_core {
// One worker operation, bound to the generation captured by the caller.
class SyncEngine {
    IAuthService& auth_;
    EventBus& events_;
    const std::shared_ptr<auth_session::State>& session_;
    const auth_session::Snapshot& snapshot_;
    const std::atomic<bool>& cancelled_;
    std::unique_lock<std::recursive_mutex> lock_;
    const SyncConfig& config_;
    Json discovered_state_;
    Json get(const std::string& path);
    Json request_state();
    void relock();
    std::string publish(MediaWrite write);

  public:
    HistoryStore& store;
    SyncEngine(IAuthService&,
               EventBus&,
               const std::shared_ptr<auth_session::State>&,
               const auth_session::Snapshot&,
               const std::atomic<bool>&,
               HistoryStore&);
    Json synchronize();
    void ensure_epoch();
    HistoryPage fetch(std::optional<std::int64_t> upper, std::size_t count);
    void apply_committed_message(const std::string& epoch, std::int64_t latest, const ChatMessageItem& item);
    std::string resolve_media(const std::string& uuid, const std::string& purpose, bool download);
    std::string
    store_media(std::string uuid, std::string purpose, std::vector<std::byte> bytes, const std::string& ext);
};
} // namespace agentluo::sync_core
