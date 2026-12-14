#pragma once
#include <agentluo/support/byte_budget.hpp>
#include <agentluo/support/json_budget.hpp>
#include <stdexcept>

namespace agentluo::preferences_detail {
constexpr std::size_t kPreferenceBytes = 64 * 1024;
constexpr std::size_t kResponseBytes = 512 * 1024;
// 同时覆盖接收、解析和覆盖操作副本，已完成 future 释放前仍占用此额度。
constexpr std::size_t kTaskWorkingBytes = 2 * 1024 * 1024;
constexpr std::size_t kTotalWorkingBytes = 5 * 1024 * 1024;

inline std::size_t json_bytes(const Json& value) {
    const auto bytes = estimate_json_bytes(value, kPreferenceBytes, {.max_depth = 16, .node_bytes = 128});
    if (bytes > kPreferenceBytes)
        throw std::length_error("preferences JSON byte limit");
    return bytes;
}

inline ByteLease reserve_request(const ByteBudget& budget, std::size_t payload) {
    if (payload > kPreferenceBytes)
        throw std::length_error("preferences request byte limit");
    return budget.acquire(kTaskWorkingBytes + 4 * payload);
}
} // namespace agentluo::preferences_detail
