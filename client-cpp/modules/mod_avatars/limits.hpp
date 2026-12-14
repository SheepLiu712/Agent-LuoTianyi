#pragma once
#include <agentluo/support/http_client.hpp>
#include <cstddef>
#include <cstdint>

namespace agentluo::avatars_detail {
constexpr long kDefaultTimeoutMs = 10000;
constexpr long kMinimumTimeoutMs = 100;
constexpr long kMaximumTimeoutMs = 300000;
constexpr std::size_t kMaximumImageUriCharacters = 2796236;
// 两侧各允许 2 MiB 图片的 data URI，再给版本、令牌和 JSON 结构留 64 KiB。
constexpr std::size_t kMaximumAvatarResponseBytes = 2 * kMaximumImageUriCharacters + 64 * 1024;
constexpr http::ResponseLimits kAvatarResponseLimits{.body_bytes = kMaximumAvatarResponseBytes,
                                                     .buffered_bytes = kMaximumAvatarResponseBytes};
constexpr std::uint64_t kIdentityHashOffset = 14695981039346656037ULL;
constexpr std::uint64_t kIdentityHashPrime = 1099511628211ULL;

constexpr std::size_t kRevisionBytes = 1024;
constexpr std::size_t kTokenBytes = 4096;
constexpr std::size_t kIdentityBytes = 8192;
constexpr std::size_t kKeyBytes = 256;
constexpr std::size_t kNodes = 512;
constexpr unsigned kDepth = 10;
constexpr std::size_t kMetadataBytes = 64 * 1024;
constexpr std::size_t kSideBytes = kMaximumImageUriCharacters + 16 * 1024;
// 常驻快照另留一份；单任务覆盖 HTTP 缓冲、DOM、词法临时缓冲、序列化和事件/返回副本。
// 上传的转义正文另计三份（dump 增长时的新旧缓冲），不能仅按 data.size() 计费。
constexpr std::size_t kTaskWorkingBytes = 4 * kMaximumAvatarResponseBytes + 1024 * 1024;
constexpr std::size_t kTotalWorkingBytes = 48 * 1024 * 1024;
} // namespace agentluo::avatars_detail
