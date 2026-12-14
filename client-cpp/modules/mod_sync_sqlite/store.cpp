#include "store.hpp"
namespace agentluo::sync_core::sqlite {
SqliteSync::SqliteSync(std::shared_ptr<IAuthService> auth,
                       EventBus& events,
                       const Json& options,
                       std::shared_ptr<auth_session::State> session)
    : SyncService(std::move(auth), events, std::move(session), std::make_unique<Store>(options)) {
}
Store::Store(const Json& options) : HistoryStore(SyncConfig(options, false)) {
    base_ = options.contains("data_dir") ? std::filesystem::path(options.at("data_dir").get<std::string>())
                                         : storage::home() / ".cache/agentluo-cpp";
    cache_ = options.contains("cache_dir") ? std::filesystem::path(options.at("cache_dir").get<std::string>()) : base_;
    retain_messages_ = options.value("history_retention_count", std::size_t{2000});
    retain_receipts_ = options.value("pending_receipt_retention_count", std::size_t{2000});
    prune_batch_ = options.value("history_prune_batch", std::size_t{128});
    if (!prune_batch_ || prune_batch_ > static_cast<std::size_t>(INT64_MAX) || retain_messages_ > 4096 ||
        retain_receipts_ > static_cast<std::size_t>(INT64_MAX))
        throw std::invalid_argument("invalid history retention/batch");
}
Store::~Store() {
    if (database_)
        sqlite3_close_v2(database_);
}
void Store::open_account(const AccountScope& account, const std::function<std::string()>& discover) {
    const auto scope = account.key();
    const auto identity_file = base_ / (scope + ".identity");
    const bool cached = std::filesystem::exists(identity_file);
    const auto user = cached ? storage::read(identity_file) : discover();
    if (user.empty())
        throw std::runtime_error("empty history user");
    if (!cached)
        storage::atomic_write(identity_file, user);
    if (database_)
        sqlite3_close_v2(database_);
    database_ = nullptr;
    scope_.clear();
    history_user_ = user;
    const auto key = AccountScope{account.server, user, account.character}.key();
    root_ = base_ / key;
    media_root_ = cache_ / key / "media";
    std::filesystem::create_directories(root_);
    std::filesystem::create_directories(media_root_);
    open_database(scope);
}
Coverage Store::coverage() {
    Coverage ranges;
    Statement rows(database_, "SELECT lo,hi FROM coverage ORDER BY lo");
    while (rows.step())
        ranges.emplace_back(rows.number(0), rows.number(1));
    return ranges;
}
void Store::update_coverage(Range range, bool subtract) {
    Coverage touched;
    const char* filter = subtract ? "SELECT lo,hi FROM coverage WHERE hi>? AND lo<? ORDER BY lo"
                                  : "SELECT lo,hi FROM coverage WHERE hi>=? AND lo<=? ORDER BY lo";
    Statement rows(database_, filter);
    rows.bind(1, range.first);
    rows.bind(2, range.second);
    while (rows.step())
        touched.emplace_back(rows.number(0), rows.number(1));
    auto result =
        subtract ? sync_contract::subtract_coverage(touched, range) : sync_contract::merge_coverage(touched, range);
    if (touched == result)
        return;
    for (auto [lo, hi] : touched) {
        Statement erase(database_, "DELETE FROM coverage WHERE lo=? AND hi=?");
        erase.bind(1, lo);
        erase.bind(2, hi);
        erase.step();
    }
    for (auto [lo, hi] : result) {
        Statement add(database_, "INSERT INTO coverage(lo,hi) VALUES(?,?)");
        add.bind(1, lo);
        add.bind(2, hi);
        add.step();
    }
}
void Store::insert_message(const Json& item) {
    if (sync_budget::json_bytes(item) > config.limits.history_bytes)
        throw std::length_error("MEMORY_BUDGET_EXCEEDED: history message");
    const auto index = item.at("index").get<std::int64_t>();
    if (index <= 0)
        throw std::runtime_error("invalid message index");
    const auto uuid = item.at("uuid").get<std::string>();
    if (uuid.empty() || uuid.size() > 256)
        throw std::invalid_argument("invalid message identity");
    {
        Statement statement(database_, "SELECT uuid,idx FROM messages WHERE uuid=? OR idx=?");
        statement.bind(1, uuid);
        statement.bind(2, index);
        while (statement.step())
            if (statement.text(0) != uuid || statement.number(1) != index)
                throw std::invalid_argument("message identity/index conflict");
    }
    Statement statement(
        database_,
        "INSERT INTO messages(uuid,idx,body) VALUES(?,?,?) ON CONFLICT(uuid) DO UPDATE SET body=excluded.body");
    statement.bind(1, uuid);
    statement.bind(2, index);
    statement.bind(3, item.dump());
    statement.step();
}
void Store::set_epoch(const std::string& epoch, std::int64_t latest) {
    if (epoch.empty() || epoch.size() > 256 || latest < 0)
        throw std::runtime_error("invalid history state");
    const auto old = epoch_;
    const bool reset = !old.empty() && old != epoch;
    if (old == epoch)
        latest = std::max(latest_index_, latest);
    std::vector<std::string> deleted;
    Transaction transaction(*this);
    if (reset) {
        {
            Statement statement(database_, "SELECT path FROM media WHERE purpose!='assistant_tts'");
            while (statement.step())
                deleted.push_back(statement.text(0));
        }
        exec("DELETE FROM messages; DELETE FROM coverage; DELETE FROM media WHERE purpose!='assistant_tts';");
    }
    if (old != epoch)
        mark_stale(epoch);
    save_setting("history_epoch", epoch);
    save_setting("latest_index", std::to_string(latest));
    transaction.commit();
    epoch_ = epoch;
    latest_index_ = latest;
    for (const auto& path : deleted) {
        std::error_code error;
        std::filesystem::remove(path, error);
    }
}
std::vector<ChatMessageItem>
Store::load_local_window(std::int64_t after_index, std::int64_t through_index, std::size_t count) {
    count = std::min(count, config.max_messages);
    Statement statement(database_, "SELECT body FROM messages WHERE idx>? AND idx<=? ORDER BY idx DESC LIMIT ?");
    statement.bind(1, after_index);
    statement.bind(2, through_index);
    statement.bind(3,
                   static_cast<std::int64_t>(std::min<std::size_t>(count, std::numeric_limits<std::int64_t>::max())));
    std::vector<ChatMessageItem> result;
    std::size_t retained_bytes{};
    while (statement.step()) {
        auto body = Json::parse(statement.text(0));
        const auto next_bytes = sync_budget::json_bytes(body);
        if (next_bytes > config.limits.history_bytes - retained_bytes)
            break;
        retained_bytes += next_bytes;
        result.push_back(sync_contract::message(body, epoch_));
    }
    std::reverse(result.begin(), result.end());
    return result;
}
void Store::commit_history_page(
    std::span<const Json> items, Range covered, std::int64_t latest, std::size_t, std::int64_t) {
    Transaction tx(*this);
    for (const auto& item : items) {
        insert_message(item);
        reconcile_message(item, epoch_);
    }
    update_coverage(covered, false);
    if (latest != latest_index_)
        save_setting("latest_index", std::to_string(latest));
    trim_confirmed();
    tx.commit();
    latest_index_ = latest;
}

} // namespace agentluo::sync_core::sqlite
