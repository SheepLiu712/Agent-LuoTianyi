/**
 * 依赖服务消息类型与 HTTP 工具；负责 call.v1 控制帧编码、数值校验及 WebSocket 地址转换。
 */
#pragma once
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/json.hpp>
#include <agentluo/support/http_client.hpp>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <stdexcept>
#include <string>

namespace agentluo::call::detail {
inline constexpr std::size_t kReplayFrameCount = 4096;
inline constexpr std::size_t kReplayBufferBytes = 4 * 1024 * 1024;
inline constexpr std::size_t kCaptureChunkBytes = 4096;
inline constexpr std::size_t kReorderFrameCount = 256;
inline constexpr std::size_t kJsonFrameBytes = 16384;
inline constexpr std::size_t kAudioFrameBytes = 16399;
inline constexpr std::size_t kSocketBufferedBytes = 64 * 1024;
// 客户端掩码与最长 WebSocket 帧头也占传输缓冲，不能只计算业务载荷。
inline bool socket_has_room(std::size_t buffered_bytes, std::size_t payload_bytes) noexcept {
    return buffered_bytes <= kSocketBufferedBytes && payload_bytes <= kAudioFrameBytes &&
           payload_bytes + 14 <= kSocketBufferedBytes - buffered_bytes;
}

inline std::uint32_t number(const Json& value, bool allow_zero = false) {
    if (!value.is_number_integer() || value.get<std::int64_t>() < (allow_zero ? 0 : 1) ||
        value.get<std::uint64_t>() > std::numeric_limits<std::uint32_t>::max())
        throw std::invalid_argument("invalid uint32");
    return value.get<std::uint32_t>();
}

inline Json authentication(const AuthTokens& tokens) {
    return {{"type", "user_auth"},
            {"client_msg_id", "call-auth"},
            {"payload", {{"username", tokens.user_id}, {"token", tokens.message_token}}}};
}

inline std::string websocket_url(const std::string& server_url) {
    auto url = http::base(server_url);
    if (url.starts_with("https://"))
        url.replace(0, 8, "wss://");
    else if (url.starts_with("http://"))
        url.replace(0, 7, "ws://");
    else if (!url.starts_with("ws://") && !url.starts_with("wss://"))
        throw std::invalid_argument("unsupported websocket URL");
    return url + "/call_ws";
}
} // 命名空间 agentluo::call::detail
