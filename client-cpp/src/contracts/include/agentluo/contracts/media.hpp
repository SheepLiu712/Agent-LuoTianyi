#pragma once
#include <agentluo/contracts/json.hpp>
#include <cstdint>
#include <string>

namespace agentluo {
struct CacheUsage {
    std::uint64_t files{}, bytes{};
};

struct MediaCacheStats {
    CacheUsage image, user_audio, assistant_tts;
    std::uint64_t quota_mib{}, database_bytes{}, total_bytes{};
};

struct MediaRef {
    std::string purpose, mime_type, sha256, download_url;
    std::int64_t size_bytes{};
    Json metadata = Json::object();
};
}
