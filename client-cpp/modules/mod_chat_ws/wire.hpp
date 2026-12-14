/**
 * 依赖服务消息类型、OpenSSL 与时间工具；负责聊天标识、帧编码及文本和二进制消息解析。
 */
#pragma once
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/json.hpp>
#include <agentluo/contracts/media.hpp>
#include <agentluo/contracts/message.hpp>
#include <agentluo/support/sync/message_time.hpp>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <openssl/evp.h>
#include <openssl/rand.h>
#include <span>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

namespace agentluo::chat::detail::wire {
inline constexpr auto kMessageLifetime = std::chrono::seconds(240);
inline constexpr auto kPingInterval = std::chrono::seconds(10);
inline constexpr auto kHandshakeTimeout = std::chrono::seconds(20);
inline constexpr auto kPongTimeout = std::chrono::seconds(30);
inline constexpr int kRetryCount = 8;
inline constexpr std::size_t kVoiceChunkBytes = 49152;
inline std::int64_t now_ms() {
    return std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::system_clock::now().time_since_epoch())
        .count();
}
inline std::string id() {
    unsigned char random[6];
    if (RAND_bytes(random, 6) != 1)
        throw std::runtime_error("RAND_bytes failed");
    constexpr char kHexDigits[] = "0123456789abcdef";
    std::string encoded = "c-";
    for (auto byte : random) {
        encoded += kHexDigits[byte >> 4];
        encoded += kHexDigits[byte & 15];
    }
    return encoded;
}
inline Json frame(std::string type, Json payload, std::string message_id = {}) {
    return {{"type", type},
            {"client_msg_id", message_id.empty() ? id() : message_id},
            {"client_created_at_ms", now_ms()},
            {"payload", std::move(payload)}};
}

inline Json authentication(const AuthTokens& tokens) {
    return {{"type", "user_auth"},
            {"client_msg_id", id()},
            {"payload",
             {{"username", tokens.user_id},
              {"token", tokens.message_token},
              {"capabilities", Json::array({"negative_ack_v1"})}}}};
}

inline std::string websocket_url(std::string url) {
    while (!url.empty() && url.back() == '/')
        url.pop_back();
    if (url.starts_with("https://"))
        url.replace(0, 8, "wss://");
    else if (url.starts_with("http://"))
        url.replace(0, 7, "ws://");
    else if (!url.starts_with("ws://") && !url.starts_with("wss://"))
        throw std::invalid_argument("unsupported WebSocket URL");
    return url + "/chat_ws";
}
inline std::string base64(std::span<const std::byte> body) {
    if (body.size() > 16 * 1024 * 1024)
        throw std::length_error("base64 input too large");
    if (body.empty())
        return {};
    std::string encoded(4 * ((body.size() + 2) / 3), '\0');
    // EVP 还会写入结尾的空字符。
    encoded.resize(encoded.size() + 1);
    int decoded_bytes = EVP_EncodeBlock(reinterpret_cast<unsigned char*>(encoded.data()),
                                        reinterpret_cast<const unsigned char*>(body.data()),
                                        static_cast<int>(body.size()));
    encoded.resize(decoded_bytes);
    return encoded;
}
inline std::vector<std::byte> unbase64(const std::string& encoded) {
    if (encoded.empty())
        return {};
    if (encoded.size() % 4 || encoded.size() > 24 * 1024 * 1024)
        throw std::invalid_argument("invalid base64 length");
    std::size_t padding = encoded.ends_with("==") ? 2 : encoded.ends_with("=") ? 1 : 0;
    for (std::size_t i = 0; i < encoded.size() - padding; ++i) {
        unsigned char lead_byte = encoded[i];
        if (!((lead_byte >= 'A' && lead_byte <= 'Z') || (lead_byte >= 'a' && lead_byte <= 'z') ||
              (lead_byte >= '0' && lead_byte <= '9') || lead_byte == '+' || lead_byte == '/'))
            throw std::invalid_argument("invalid base64");
    }
    std::vector<std::byte> body(encoded.size() / 4 * 3);
    int decoded_bytes = EVP_DecodeBlock(reinterpret_cast<unsigned char*>(body.data()),
                                        reinterpret_cast<const unsigned char*>(encoded.data()),
                                        static_cast<int>(encoded.size()));
    if (decoded_bytes < 0)
        throw std::invalid_argument("invalid base64");
    body.resize(static_cast<std::size_t>(decoded_bytes) - padding);
    return body;
}
inline void validate_base64(const Json& value, std::size_t maximum) {
    if (!value.is_string())
        throw std::invalid_argument("expected base64 string");
    const auto& encoded = value.get_ref<const std::string&>();
    if (encoded.empty() || encoded.size() > 4 * ((maximum + 2) / 3))
        throw std::length_error("base64 payload exceeds limit");
    if (unbase64(encoded).size() > maximum)
        throw std::length_error("decoded payload exceeds limit");
}
inline std::size_t characters(const std::string& encoded) {
    std::size_t count = 0;
    for (std::size_t i = 0; i < encoded.size(); ++count) {
        auto lead_byte = static_cast<unsigned char>(encoded[i++]);
        if (lead_byte < 0x80)
            continue;
        int tail;
        std::uint32_t value, minimum_scalar;
        if (lead_byte >= 0xc2 && lead_byte <= 0xdf) {
            tail = 1;
            value = lead_byte & 31;
            minimum_scalar = 0x80;
        } else if (lead_byte >= 0xe0 && lead_byte <= 0xef) {
            tail = 2;
            value = lead_byte & 15;
            minimum_scalar = 0x800;
        } else if (lead_byte >= 0xf0 && lead_byte <= 0xf4) {
            tail = 3;
            value = lead_byte & 7;
            minimum_scalar = 0x10000;
        } else
            throw std::invalid_argument("invalid UTF-8");
        while (tail--) {
            if (i == encoded.size())
                throw std::invalid_argument("truncated UTF-8");
            auto continuation_byte = static_cast<unsigned char>(encoded[i++]);
            if ((continuation_byte & 0xc0) != 0x80)
                throw std::invalid_argument("invalid UTF-8");
            value = (value << 6) | (continuation_byte & 63);
        }
        if (value < minimum_scalar || value > 0x10ffff || (value >= 0xd800 && value <= 0xdfff))
            throw std::invalid_argument("invalid UTF-8 scalar");
    }
    return count;
}
inline std::string text(const Json& payload, const char* key) {
    auto iterator = payload.find(key);
    return iterator != payload.end() && iterator->is_string() ? iterator->get<std::string>() : std::string{};
}
inline ChatMessageItem item(const Json& body, const std::string& epoch) {
    ChatMessageItem message;
    message.uuid = body.at("uuid");
    message.role = body.value("source", body.value("role", "assistant"));
    message.type = body.value("type", "text");
    message.text = body.value("content", body.value("text", ""));
    message.chat_index = body.value("index", std::int64_t{});
    message.history_epoch = epoch;
    message.client_msg_id = text(body, "client_msg_id");
    if (message.client_msg_id.empty())
        message.client_msg_id = text(body, "client_request_id");
    message.data = body;
    if (body.contains("timestamp"))
        message.timestamp = sync_contract::message_time(body.at("timestamp"));
    for (const auto& media : body.value("media", Json::array())) {
        MediaRef reference;
        reference.purpose = media.value("purpose", "");
        reference.mime_type = media.value("mime_type", "");
        reference.sha256 = media.value("sha256", "");
        reference.size_bytes = media.value("byte_length", std::int64_t{});
        reference.download_url = text(media, "download_url");
        reference.metadata = media;
        message.media_refs.push_back(std::move(reference));
    }
    return message;
}
} // 命名空间 agentluo::chat::detail::wire
