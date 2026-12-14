#include "sync_engine.hpp"
#include "media_policy.hpp"
#include <set>

namespace agentluo::sync_core {
SyncEngine::SyncEngine(IAuthService& auth,
                       EventBus& events,
                       const std::shared_ptr<auth_session::State>& session,
                       const auth_session::Snapshot& snapshot,
                       const std::atomic<bool>& cancelled,
                       HistoryStore& backend)
    : auth_(auth), events_(events), session_(session), snapshot_(snapshot), cancelled_(cancelled),
      lock_(sync_session::guard(auth, session, snapshot)), config_(backend.config), store(backend) {
    AccountScope scope{snapshot.server, snapshot.tokens.user_id, config_.character};
    if (scope.key() != store.scope_)
        store.open_account(scope, [&] {
            discovered_state_ = request_state();
            return discovered_state_.at("user_id").get<std::string>();
        });
}
void SyncEngine::relock() {
    lock_ = sync_session::guard(auth_, session_, snapshot_);
}
Json SyncEngine::get(const std::string& path) {
    lock_.unlock();
    auto response = sync_session::authorized(
        auth_, session_, snapshot_, "GET", path, nullptr, config_.timeout_ms, config_.ca_file, &cancelled_);
    relock();
    return response.checked();
}
Json SyncEngine::request_state() {
    auto state = get("/history/state?character_id=" + http::encode(config_.character));
    sync_contract::validate_history_state(state, config_.character);
    return state;
}
Json SyncEngine::synchronize() {
    auto state = discovered_state_.is_null() ? request_state() : std::exchange(discovered_state_, Json{});
    sync_contract::validate_history_state(state, config_.character, store.epoch_, store.latest_index_);
    const auto user = state.at("user_id").get<std::string>();
    if (!store.history_user_.empty() && store.history_user_ != user)
        throw std::runtime_error("history account identity changed; reopen cache scope");
    const auto old = store.epoch_;
    store.set_epoch(state.at("history_epoch"), state.at("latest_index"));
    store.history_user_ = user;
    if (!old.empty() && old != store.epoch_)
        events_.publish(CacheResetEvent{old, store.epoch_});
    return state;
}
void SyncEngine::ensure_epoch() {
    if (store.epoch_.empty())
        synchronize();
}
HistoryPage SyncEngine::fetch(std::optional<std::int64_t> upper, std::size_t count) {
    if (upper.value_or(0) < 0 || count > INT64_MAX)
        throw std::invalid_argument("invalid history window");
    if (!count)
        return {};
    count = std::min(count, config_.max_messages);
    auto through = [&] {
        if (store.epoch_.empty())
            return upper.value_or(0);
        return std::min(upper.value_or(store.latest_index_), store.latest_index_);
    };
    auto lower = [&](const auto& items) -> std::int64_t {
        return items.size() == count ? items.front().chat_index - 1 : 0;
    };
    auto missing_range = [&] {
        const auto items = store.load_local_window(0, through(), count);
        return sync_contract::find_coverage_gap(store.coverage(), lower(items), through());
    };
    try {
        ensure_epoch();
        const auto max_pages = std::min(store.coverage().size(), config_.max_messages + 1) + count + 1;
        bool refreshed = false;
        std::set<Range> attempted;
        auto missing = missing_range();
        for (std::size_t pages = 0; missing && pages < max_pages; ++pages) {
            // A byte-limited window can reopen an earlier gap while filling a different one.
            if (!attempted.insert(*missing).second)
                break;
            Json page;
            try {
                page = get(
                    sync_wire::history_path(config_.character, store.epoch_, missing->first, missing->second, count));
            } catch (const ProtocolError& error) {
                if (error.status != 409 || error.code != "HISTORY_EPOCH_MISMATCH" || refreshed)
                    throw;
                refreshed = true;
                discovered_state_ = nullptr;
                synchronize();
                attempted.clear();
                missing = missing_range();
                continue;
            }
            const auto covered = sync_contract::validate_history_page(
                page, store.epoch_, *missing, std::min(count, sync_wire::kHistoryPageCount));
            const auto& items = page.at("items").get_ref<const Json::array_t&>();
            std::size_t bytes{};
            for (const auto& item : items) {
                bytes += sync_budget::json_bytes(item, config_.limits.history_bytes) + 64;
                if (bytes > config_.limits.history_bytes)
                    throw std::length_error("MEMORY_BUDGET_EXCEEDED: history page");
            }
            store.commit_history_page(items, covered, store.latest_index_, count, through());
            missing = missing_range();
        }
    } catch (const http::TransportError&) {
        if (cancelled_.load())
            throw;
    } catch (const ProtocolError& error) {
        if (error.status < 500)
            throw;
    }
    if (!lock_.owns_lock())
        relock();
    HistoryPage page;
    page.history_epoch = store.epoch_;
    page.items = store.load_local_window(0, through(), count);
    const auto after = lower(page.items);
    const auto coverage = store.coverage();
    page.covered_range = {{"after_index", after},
                          {"through_index", through()},
                          {"complete", sync_contract::is_range_covered(coverage, after, through())}};
    // A terminal server page proves the entire gap, including empty slots before the first row.
    page.has_more = after > 0 && (!sync_contract::is_range_covered(coverage, 0, after) ||
                                  !store.load_local_window(0, after, 1).empty());
    store.evict();
    return page;
}
void SyncEngine::apply_committed_message(const std::string& epoch, std::int64_t latest, const ChatMessageItem& item) {
    if (item.chat_index <= 0 || item.chat_index > latest || epoch.empty() || epoch.size() > 256 ||
        (!item.history_epoch.empty() && item.history_epoch != epoch))
        throw std::invalid_argument("invalid committed index or epoch");
    const auto body = sync_wire::committed_body(item);
    sync_contract::validate_message(body, epoch, false);
    if (sync_budget::json_bytes(body, config_.limits.history_bytes) + 64 > config_.limits.history_bytes)
        throw std::length_error("MEMORY_BUDGET_EXCEEDED: history message");
    if (store.epoch_.empty())
        store.set_epoch(epoch, latest);
    else if (store.epoch_ != epoch) {
        synchronize();
        if (store.epoch_ != epoch)
            return;
    }
    store.commit_history_page(
        {&body, 1}, {item.chat_index - 1, item.chat_index}, std::max(latest, store.latest_index_), 0, latest);
    store.evict();
}
std::string SyncEngine::publish(MediaWrite write) {
    auto path = store.publish_media(std::move(write));
    lock_.unlock();
    store.evict();
    relock();
    return std::filesystem::exists(path) ? path : std::string{};
}
std::string
SyncEngine::store_media(std::string uuid, std::string purpose, std::vector<std::byte> bytes, const std::string& ext) {
    ensure_epoch();
    const auto path = media_filename(store, uuid, purpose, ext);
    lock_.unlock();
    auto file = std::make_unique<AtomicFile>(path);
    file->write({reinterpret_cast<const char*>(bytes.data()), bytes.size()});
    relock();
    return publish({std::move(uuid), std::move(purpose), path, std::move(bytes), std::nullopt, std::move(file)});
}
std::string SyncEngine::resolve_media(const std::string& uuid, const std::string& purpose, bool download) {
    validate_media_key(uuid, purpose);
    auto cached = store.media_path(uuid, purpose);
    if (!download || !cached.empty() || purpose == "assistant_tts")
        return cached;
    ensure_epoch();
    for (int attempt = 0;; ++attempt) {
        lock_.unlock();
        try {
            auto medium = sync_wire::download_media(
                auth_,
                config_.character,
                store.epoch_,
                uuid,
                purpose,
                config_.timeout_ms,
                config_.ca_file,
                [&](const auto& ext) {
                    return media_filename(store, uuid, purpose, ext);
                },
                std::min<std::uint64_t>(config_.maximum_download_bytes, config_.quota_bytes),
                &cancelled_,
                session_,
                snapshot_);
            relock();
            if (!medium)
                return {};
            auto path =
                publish({uuid, purpose, medium->path_, {}, medium->size_bytes_, std::move(medium->staged_file_)});
            if (path.empty())
                throw http::CapacityError("downloaded media exceeds available cache quota");
            return path;
        } catch (const ProtocolError& error) {
            if (attempt || error.status != 409 || error.code != "HISTORY_EPOCH_MISMATCH")
                throw;
            relock();
            discovered_state_ = nullptr;
            synchronize();
        } catch (const http::TransportError&) {
            if (cancelled_.load())
                throw;
            relock();
            return {};
        }
    }
}
} // namespace agentluo::sync_core
