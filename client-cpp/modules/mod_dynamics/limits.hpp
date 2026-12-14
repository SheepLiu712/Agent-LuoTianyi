#pragma once
#include <agentluo/support/byte_budget.hpp>
#include <agentluo/support/json_budget.hpp>
#include <stdexcept>

namespace agentluo::dynamics_detail {
constexpr std::size_t kContentBytes = 80 * 1024;
constexpr std::size_t kIdentifierBytes = 1024;
constexpr std::size_t kResponseBytes = 512 * 1024;
constexpr std::size_t kStructureBytes = 1024 * 1024;
// 预留接收字符串扩容、受限 DOM 和 DTO 字段副本；并非进程 RSS 限制。
constexpr std::size_t kTaskWorkingBytes = 3 * 1024 * 1024;
constexpr std::size_t kTotalWorkingBytes = 7 * 1024 * 1024;

inline void check_string(const std::string& value, std::size_t limit) {
    if (value.size() > limit || value.capacity() > 2 * limit)
        throw std::length_error("dynamics field byte limit");
}

inline std::size_t json_bytes(const Json& value, std::size_t limit) {
    const auto bytes = estimate_json_bytes(value, limit, {.max_depth = 16, .node_bytes = 128});
    if (bytes > limit)
        throw std::length_error("dynamics JSON byte limit");
    return bytes;
}

inline ByteLease reserve_request(const ByteBudget& budget, std::size_t payload) {
    if (payload > (kTotalWorkingBytes - kTaskWorkingBytes) / 3)
        throw std::length_error("dynamics request byte limit");
    return budget.acquire(kTaskWorkingBytes + 3 * payload);
}
} // namespace agentluo::dynamics_detail
