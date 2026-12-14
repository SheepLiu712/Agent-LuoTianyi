#pragma once
#include "sync_engine.hpp"

namespace agentluo::sync_core {
class SyncService : public ISyncService {
    std::shared_ptr<IAuthService> auth_;
    EventBus& events_;
    std::shared_ptr<auth_session::State> session_;
    std::unique_ptr<HistoryStore> store_;
    std::atomic<bool> cancelled_{};
    bounded::Executor executor_{10 * 1024 * 1024};

    template <class Function> auto submit(Function function, std::size_t bytes = 1024) {
        return sync_session::submit(
            executor_,
            *auth_,
            session_,
            [this, function = std::move(function)](const auth_session::Snapshot& snapshot) mutable {
                SyncEngine engine(*auth_, events_, session_, snapshot, cancelled_, *store_);
                return function(engine);
            },
            bytes);
    }

  public:
    SyncService(std::shared_ptr<IAuthService>,
                EventBus&,
                std::shared_ptr<auth_session::State>,
                std::unique_ptr<HistoryStore>);
    ~SyncService() override;
    void stop();
    std::future<Json> synchronize() override;
    std::future<HistoryPage> fetch_page(std::optional<std::int64_t> through, std::size_t count) override;
    std::future<std::vector<ChatMessageItem>> cached_history(std::int64_t before, std::size_t count) override;
    std::future<void> apply_committed_message(std::string epoch, std::int64_t latest, ChatMessageItem item) override;
    std::future<std::string>
    store_media(std::string uuid, std::string purpose, std::vector<std::byte> bytes, std::string ext) override;
    std::future<std::string> get_media_path(std::string uuid, std::string purpose) override;
    std::future<std::string> fetch_media_if_needed(std::string uuid, std::string purpose) override;
    std::future<MediaCacheStats> cache_stats() override;
    std::future<void> set_cache_quota_mib(std::uint64_t mib) override;
    std::future<void> prune_cache(std::string scope) override;
    std::future<void> put_pending(PendingRequest request) override;
    std::future<void> confirm_pending(std::string id, Json receipt) override;
    std::future<std::vector<PendingRequest>> list_pending() override;
    std::future<void> remove_pending(std::string id) override;
};
} // namespace agentluo::sync_core
