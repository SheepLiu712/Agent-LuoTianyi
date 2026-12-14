#pragma once
#include <agentluo/contracts/message.hpp>
#include <agentluo/contracts/json.hpp>
#include <agentluo/contracts/media.hpp>
#include <cstddef>
#include <cstdint>
#include <future>
#include <optional>
#include <string>
#include <vector>

namespace agentluo {
struct CacheResetEvent {
    static constexpr const char* kEventId = "agentluo.cache_reset.v1";
    std::string old_epoch, history_epoch;
};

struct PendingRequest {
    std::string request_id, epoch;
    Json body = Json::object(), receipt = nullptr;
};

struct HistoryPage {
    int protocol_version{2};
    std::string history_epoch;
    std::vector<ChatMessageItem> items;
    Json covered_range = Json::object();
    bool has_more{false};
};

struct ServerAckEvent {
    static constexpr const char* kEventId = "agentluo.server_ack.v1";
    std::string reply_to;
    Json receipt = Json::object();
};

class ISyncService {
  public:
    static constexpr const char* kServiceId = "agentluo.sync.v1";
    virtual ~ISyncService() = default;
    virtual std::future<Json> synchronize() = 0;
    virtual std::future<HistoryPage> fetch_page(std::optional<std::int64_t> through_index, std::size_t count) = 0;
    virtual std::future<void>
    apply_committed_message(std::string epoch, std::int64_t latest_index, ChatMessageItem item) = 0;
    virtual std::future<std::string>
    store_media(std::string uuid, std::string purpose, std::vector<std::byte> bytes, std::string ext) = 0;
    virtual std::future<std::string> get_media_path(std::string uuid, std::string purpose) = 0;
    virtual std::future<std::string> fetch_media_if_needed(std::string uuid, std::string purpose) = 0;
    virtual std::future<void> put_pending(PendingRequest request) = 0;
    virtual std::future<void> confirm_pending(std::string request_id, Json receipt) = 0;
    virtual std::future<std::vector<PendingRequest>> list_pending() = 0;
    virtual std::future<void> remove_pending(std::string request_id) = 0;
    virtual std::future<std::vector<ChatMessageItem>> cached_history(std::int64_t before_index, std::size_t limit) = 0;
    virtual std::future<MediaCacheStats> cache_stats() = 0;
    virtual std::future<void> set_cache_quota_mib(std::uint64_t mib) = 0;
    // scope: all|image|user_audio。assistant_tts 始终受保护，配额淘汰也不例外。
    virtual std::future<void> prune_cache(std::string scope) = 0;
};
}
