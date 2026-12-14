#pragma once
#include <agentluo/support/sync/sync_budget.hpp>
#include <agentluo/support/sync/sync_wire.hpp>
#include <cmath>

namespace agentluo::sync_core {
struct AccountScope {
    std::string server, user, character;
    std::string key() const {
        return storage::hash(Json::array({server, user, character}).dump());
    }
};

struct SyncConfig {
    sync_budget::Limits limits;
    std::string character, ca_file;
    long timeout_ms;
    std::size_t maximum_download_bytes, max_messages;
    std::uint64_t quota_bytes{}, max_quota_mib;

    SyncConfig(const Json& config, bool memory)
        : limits(config), character(config.value("character_id", "luotianyi")), ca_file(config.value("ca_file", "")),
          timeout_ms(config.value("timeout_ms", 10000L)),
          maximum_download_bytes(config.value("max_download_bytes", sync_wire::kDefaultMediaDownloadBytes)),
          max_messages(config.value(memory ? "max_messages" : "max_history_messages", std::size_t{2000})),
          max_quota_mib(memory ? 16 : UINT64_MAX / sync_wire::kBytesPerMib) {
        if (!maximum_download_bytes || maximum_download_bytes > sync_wire::kMaximumMediaDownloadBytes)
            throw std::invalid_argument("max_download_bytes must be 1..536870912");
        if (!max_messages || max_messages > 4096)
            throw std::invalid_argument("invalid history capacity");
        const double quota = memory ? config.value("max_media_mib", 2.0) : config.value("limit_mib", 512.0);
        if (!std::isfinite(quota) || quota < 0 || quota > max_quota_mib)
            throw std::invalid_argument("invalid cache quota");
        quota_bytes = static_cast<std::uint64_t>(quota * sync_wire::kBytesPerMib);
    }
};
} // namespace agentluo::sync_core
