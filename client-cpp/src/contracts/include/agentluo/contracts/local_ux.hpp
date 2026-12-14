#pragma once
#include <agentluo/contracts/media.hpp>
#include <cstdint>
#include <future>
#include <optional>
#include <string>
#include <vector>

namespace agentluo {
struct LocalDraft {
    std::string text, staged_image_path;
};

class ILocalUxService {
  public:
    static constexpr const char* kServiceId = "agentluo.local_ux.v1";
    virtual ~ILocalUxService() = default;
    virtual std::future<void>
    save_draft(std::string account_key, std::string text, std::string staged_image_path = {}) = 0;
    virtual std::future<std::optional<LocalDraft>> load_draft(std::string account_key) = 0;
    virtual std::future<void> clear_draft(std::string account_key) = 0;
    virtual std::future<void> set_reading_anchor(std::string account_key, std::string message_uuid) = 0;
    virtual std::future<std::string> get_reading_anchor(std::string account_key) = 0;
    virtual std::future<std::vector<std::string>> list_quick_prompts() = 0;
    virtual std::future<void> set_quick_prompts(std::vector<std::string> prompts) = 0;
    virtual std::future<MediaCacheStats> cache_stats() = 0;
    virtual std::future<void> set_cache_quota_mib(std::uint64_t mib) = 0;
    virtual std::future<void> prune_cache(std::string scope = "all") = 0;
};
}
