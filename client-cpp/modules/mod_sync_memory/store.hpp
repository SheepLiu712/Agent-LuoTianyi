#pragma once
#include "sync_service.hpp"
#include <deque>
#include <map>
namespace agentluo::sync_core::memory {
class MemorySync final : public SyncService {
  public:
    MemorySync(std::shared_ptr<IAuthService>, EventBus&, const Json&, std::shared_ptr<auth_session::State>);
};
class Store final : public HistoryStore {
    std::map<std::int64_t, Json> messages_;
    Coverage coverage_;
    std::vector<PendingRequest> pending_;
    std::map<std::string, std::string> confirmed_semantics_;
    struct Tombstone {
        std::string epoch_hash, semantics_hash;
    };
    std::map<std::string, Tombstone> tombstones_;
    std::deque<std::string> tombstone_order_;
    static constexpr std::size_t kTombstoneLimit = 4096;
    struct Medium {
        std::string uuid_, purpose_, epoch_, path_, scope_;
        std::vector<std::byte> bytes_;
        std::int64_t used_{};
        std::optional<std::size_t> file_bytes_;
        std::size_t size_bytes() const {
            return file_bytes_.value_or(bytes_.size());
        }
        std::size_t retained_bytes() const {
            return file_bytes_.value_or(bytes_.capacity());
        }
    };
    std::vector<Medium> media_;

    static void remove_file(const Medium&);
    void trim_confirmed();
    void remember_confirmed(const PendingRequest&, const std::string&);
    void trim_messages(std::size_t retain_latest, std::int64_t through);
    void record_receipt(const std::string&, const std::string&, const Json&) override;

  public:
    explicit Store(const Json&);
    ~Store() override;
    void open_account(const AccountScope&, const std::function<std::string()>& discover) override;
    void set_epoch(const std::string&, std::int64_t) override;
    Coverage coverage() override {
        return coverage_;
    }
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

} // namespace agentluo::sync_core::memory
