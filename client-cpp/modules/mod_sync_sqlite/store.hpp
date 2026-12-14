#pragma once
#include "schema.hpp"
#include "sync_service.hpp"
namespace agentluo::sync_core::sqlite {
class SqliteSync final : public SyncService {
  public:
    SqliteSync(std::shared_ptr<IAuthService>, EventBus&, const Json&, std::shared_ptr<auth_session::State>);
};
class Store final : public HistoryStore {
    sqlite3* database_{};
    std::filesystem::path base_, cache_, root_;
    std::size_t retain_messages_{}, retain_receipts_{}, prune_batch_{};
    void exec(const char* sql);
    struct Transaction {
        Store& owner_;
        bool committed_{};
        explicit Transaction(Store& owner) : owner_(owner) {
            owner_.exec("BEGIN IMMEDIATE");
        }
        void commit() {
            owner_.exec("COMMIT");
            committed_ = true;
        }
        ~Transaction() {
            if (!committed_)
                sqlite3_exec(owner_.database_, "ROLLBACK", nullptr, nullptr, nullptr);
        }
    };

    std::string setting(const std::string&, std::string fallback = {});
    void save_setting(const std::string&, const std::string&);
    void open_database(const std::string&);
    void remember_confirmed(const PendingRequest&, const std::string&);
    void save_pending_size(const PendingRequest&);
    void trim_confirmed();
    void check_pending_capacity(std::size_t incoming_bytes = 0, std::size_t incoming_count = 0);
    void mark_stale(const std::string& epoch);
    void insert_message(const Json&);
    void update_coverage(Range range, bool subtract);
    static std::uintmax_t file_bytes(const std::filesystem::path&);
    std::uintmax_t database_bytes() const;
    std::uintmax_t total_bytes() const;
    void collect_orphans();
    void compact();
    void prune_history(bool for_quota = false);
    void prune_receipts();
    void record_receipt(const std::string&, const std::string&, const Json&) override;

  public:
    explicit Store(const Json&);
    ~Store() override;
    void open_account(const AccountScope&, const std::function<std::string()>& discover) override;
    void set_epoch(const std::string&, std::int64_t) override;
    Coverage coverage() override;
    std::vector<ChatMessageItem> load_local_window(std::int64_t, std::int64_t, std::size_t) override;
    void commit_history_page(std::span<const Json>, Range, std::int64_t, std::size_t, std::int64_t) override;
    void save_pending(PendingRequest, const std::string&) override;
    void confirm_pending(const std::string&, const Json&) override;
    std::vector<PendingRequest> list_pending(std::size_t, const Reserve&) override;
    void remove_pending(const std::string&) override;
    std::string media_path(const std::string&, const std::string&) override;
    std::string publish_media(MediaWrite) override;
    MediaCacheStats cache_stats() override;
    void prune_cache(const std::string&) override;
    void evict() override;
};

} // namespace agentluo::sync_core::sqlite
