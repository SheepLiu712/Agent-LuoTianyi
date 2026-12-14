#pragma once
#include <agentluo/support/sync/coverage.hpp>
#include <agentluo/support/sync/message_mapping.hpp>
#include <set>

namespace agentluo::sync_contract {
inline std::int64_t history_index(const Json& value) {
    if (!value.is_number_integer() || value.get<std::int64_t>() < 0)
        throw std::invalid_argument("invalid history index");
    return value.get<std::int64_t>();
}
inline void validate_history_state(const Json& state,
                                   const std::string& character,
                                   const std::string& epoch = {},
                                   std::int64_t latest = 0) {
    const auto next = optional_string(state, "history_epoch");
    if (optional_string(state, "character_id") != character || character.empty() ||
        optional_string(state, "user_id").empty() || next.empty() || next.size() > 256)
        throw std::runtime_error("invalid history state identity");
    if (history_index(state.at("latest_index")) < latest && next == epoch)
        throw std::runtime_error("history index regressed within epoch");
}
inline bool media_purpose(const std::string& purpose) {
    return purpose == "image" || purpose == "user_audio" || purpose == "assistant_tts";
}
inline void validate_message(const Json& item, const std::string& epoch, bool history = true) {
    const auto uuid = optional_string(item, "uuid");
    if (uuid.empty() || uuid.size() > 256 || !history_index(item.at("index")) ||
        (history && !item.contains("timestamp")) || optional_string(item, "client_request_id").size() > 256)
        throw std::invalid_argument("invalid history message");
    if (item.contains("media")) {
        const auto& media = item.at("media");
        if (!media.is_array())
            throw std::invalid_argument("invalid message media");
        std::set<std::string> purposes;
        for (const auto& ref : media) {
            const auto purpose = optional_string(ref, "purpose");
            if (!media_purpose(purpose) || !purposes.insert(purpose).second ||
                ((history || ref.contains("available")) && !ref.at("available").is_boolean()))
                throw std::invalid_argument("invalid message media reference");
        }
    }
    // Exercise the exact conversion used on cache reads before committing any coverage.
    (void)message(item, epoch);
}
inline Range validate_history_page(const Json& page, const std::string& epoch, Range requested, std::size_t limit) {
    const auto& items = page.at("items");
    if (epoch.empty() || page.at("history_epoch") != epoch || !items.is_array() || items.size() > limit ||
        (page.contains("protocol_version") && history_index(page.at("protocol_version")) != 2))
        throw std::runtime_error("invalid history response");
    const auto& bounds = page.at("covered_range");
    const auto lo = history_index(bounds.at("after_index")), hi = history_index(bounds.at("through_index"));
    if (requested.first < 0 || lo < requested.first || lo >= hi || hi != requested.second ||
        (page.contains("snapshot_latest_index") && history_index(page.at("snapshot_latest_index")) < hi))
        throw std::runtime_error("invalid history coverage");
    const bool more = lo > requested.first;
    if ((page.contains("has_more") && page.at("has_more") != more) ||
        (more && page.contains("has_more") && items.size() != limit))
        throw std::runtime_error("inconsistent history continuation");
    if (page.contains("next_boundary")) {
        const auto& boundary = page.at("next_boundary");
        if (more ? history_index(boundary) != lo : !boundary.is_null())
            throw std::runtime_error("invalid history boundary");
    }
    std::set<std::string> identities;
    auto previous = lo;
    for (const auto& item : items) {
        validate_message(item, epoch);
        const auto index = history_index(item.at("index"));
        if (index <= previous || index > hi || !identities.insert(item.at("uuid").get<std::string>()).second)
            throw std::runtime_error("invalid message order, range or duplicate uuid");
        previous = index;
    }
    return {lo, hi};
}
inline bool validate_media_status(const Json& status,
                                  const std::string& epoch,
                                  const std::string& uuid,
                                  const std::string& purpose) {
    const auto& items = status.at("items");
    if (status.at("history_epoch") != epoch || !items.is_array() || items.size() != 1)
        throw std::runtime_error("invalid media status response");
    const auto& item = items.front();
    if (optional_string(item, "message_uuid") != uuid || optional_string(item, "purpose") != purpose)
        throw std::runtime_error("media status identity mismatch");
    return item.at("available").get<bool>();
}
} // namespace agentluo::sync_contract
