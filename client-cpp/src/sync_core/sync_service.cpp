#include "sync_service.hpp"
#include "media_policy.hpp"

namespace agentluo::sync_core {
SyncService::SyncService(std::shared_ptr<IAuthService> auth,
                         EventBus& events,
                         std::shared_ptr<auth_session::State> session,
                         std::unique_ptr<HistoryStore> store)
    : auth_(std::move(auth)), events_(events), session_(std::move(session)), store_(std::move(store)) {
    if (!session_ || !auth_)
        throw std::invalid_argument("internal authentication session missing");
}
SyncService::~SyncService() {
    stop();
}
void SyncService::stop() {
    cancelled_ = true;
    executor_.stop();
}
std::future<Json> SyncService::synchronize() {
    return submit([](SyncEngine& engine) {
        return engine.synchronize();
    });
}
std::future<HistoryPage> SyncService::fetch_page(std::optional<std::int64_t> through, std::size_t count) {
    return submit([through, count](SyncEngine& engine) {
        return engine.fetch(through, count);
    });
}
std::future<std::vector<ChatMessageItem>> SyncService::cached_history(std::int64_t before, std::size_t count) {
    return submit([before, count](SyncEngine& engine) {
        auto& store = engine.store;
        return store.load_local_window(
            0, before > 0 ? before - 1 : store.latest_index_, std::min(count, store.config.max_messages));
    });
}
std::future<void> SyncService::apply_committed_message(std::string epoch, std::int64_t latest, ChatMessageItem item) {
    const auto bytes = sync_budget::message_bytes(item) + epoch.capacity();
    return submit(
        [epoch = std::move(epoch), latest, item = std::move(item)](SyncEngine& engine) {
            engine.apply_committed_message(epoch, latest, item);
        },
        bytes);
}
std::future<std::string>
SyncService::store_media(std::string uuid, std::string purpose, std::vector<std::byte> bytes, std::string ext) {
    const auto retained = bytes.capacity() + uuid.capacity() + purpose.capacity() + ext.capacity() + 1024;
    return submit(
        [uuid = std::move(uuid), purpose = std::move(purpose), bytes = std::move(bytes), ext = std::move(ext)](
            SyncEngine& engine) mutable {
            return engine.store_media(std::move(uuid), std::move(purpose), std::move(bytes), ext);
        },
        retained);
}
std::future<std::string> SyncService::get_media_path(std::string uuid, std::string purpose) {
    const auto retained = uuid.capacity() + purpose.capacity() + 1024;
    return submit(
        [uuid = std::move(uuid), purpose = std::move(purpose)](SyncEngine& engine) {
            return engine.resolve_media(uuid, purpose, false);
        },
        retained);
}
std::future<std::string> SyncService::fetch_media_if_needed(std::string uuid, std::string purpose) {
    const auto retained = uuid.capacity() + purpose.capacity() + 1024;
    return submit(
        [uuid = std::move(uuid), purpose = std::move(purpose)](SyncEngine& engine) {
            return engine.resolve_media(uuid, purpose, true);
        },
        retained);
}
std::future<MediaCacheStats> SyncService::cache_stats() {
    return submit([](SyncEngine& engine) {
        return engine.store.cache_stats();
    });
}
std::future<void> SyncService::set_cache_quota_mib(std::uint64_t mib) {
    return submit([mib](SyncEngine& engine) {
        set_cache_quota(engine.store, mib);
    });
}
std::future<void> SyncService::prune_cache(std::string scope) {
    return submit([scope = std::move(scope)](SyncEngine& engine) {
        prune_media(engine.store, scope);
    });
}
std::future<void> SyncService::put_pending(PendingRequest request) {
    const auto bytes = sync_budget::request_bytes(request);
    return submit(
        [request = std::move(request)](SyncEngine& engine) mutable {
            engine.ensure_epoch();
            engine.store.put_pending(std::move(request), engine.store.epoch_);
        },
        bytes);
}
std::future<void> SyncService::confirm_pending(std::string id, Json receipt) {
    const auto bytes = sync_budget::json_bytes(receipt) + id.capacity() + 1024;
    return submit(
        [id = std::move(id), receipt = std::move(receipt)](SyncEngine& engine) {
            engine.store.confirm_pending(id, receipt);
        },
        bytes);
}
std::future<std::vector<PendingRequest>> SyncService::list_pending() {
    return sync_session::submit_snapshot(
        executor_, *auth_, session_, [this](const auto& snapshot, const Reserve& reserve) {
            SyncEngine engine(*auth_, events_, session_, snapshot, cancelled_, *store_);
            return store_->list_pending(sync_session::retained_bytes(snapshot) + 1024, reserve);
        });
}
std::future<void> SyncService::remove_pending(std::string id) {
    return submit([id = std::move(id)](SyncEngine& engine) {
        engine.store.remove_pending(id);
    });
}
} // namespace agentluo::sync_core
