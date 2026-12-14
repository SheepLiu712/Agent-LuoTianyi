#pragma once
#include <agentluo/contracts/sync.hpp>
#include <agentluo/support/atomic_file.hpp>
#include <memory>
#include <optional>

namespace agentluo::sync_core {
struct MediaWrite {
    std::string uuid, purpose, path;
    std::vector<std::byte> bytes;
    std::optional<std::size_t> downloaded_bytes;
    std::unique_ptr<AtomicFile> file;
};
class MediaCache {
  public:
    virtual ~MediaCache() = default;
    virtual std::string media_path(const std::string& uuid, const std::string& purpose) = 0;
    virtual std::string publish_media(MediaWrite write) = 0;
    virtual MediaCacheStats cache_stats() = 0;
    virtual void prune_cache(const std::string& scope) = 0;
    virtual void evict() = 0;
};
} // namespace agentluo::sync_core
