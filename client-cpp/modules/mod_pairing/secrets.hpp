/**
 * 依赖 Linux 随机数接口，生成配对凭据并执行不提前退出的 secret 比较。
 */
#pragma once

#include <cstddef>
#include <algorithm>
#include <array>
#include <cerrno>
#include <cstdint>
#include <stdexcept>
#include <string>
#include <sys/random.h>

namespace agentluo::pairing_detail {
inline constexpr std::size_t kSecretTokenBytes = 32;
inline constexpr std::size_t kPairingCodeDigits = 6;
inline constexpr std::uint32_t kPairingCodeRange = 1000000;
inline constexpr std::uint32_t kUniformCodeLimit = 4294000000U;

inline void random_bytes(void* data, std::size_t length) {
    auto* cursor = static_cast<unsigned char*>(data);
    while (length) {
        const auto received_bytes = ::getrandom(cursor, length, 0);
        if (received_bytes < 0 && errno == EINTR)
            continue;
        if (received_bytes <= 0)
            throw std::runtime_error("pairing entropy unavailable");
        cursor += received_bytes;
        length -= static_cast<std::size_t>(received_bytes);
    }
}
inline std::string new_token() {
    std::array<unsigned char, kSecretTokenBytes> bytes{};
    random_bytes(bytes.data(), bytes.size());
    constexpr const char* kHexDigits = "0123456789abcdef";
    std::string token;
    for (auto byte : bytes) {
        token += kHexDigits[byte >> 4];
        token += kHexDigits[byte & 15];
    }
    return token;
}
inline std::string new_code() {
    std::uint32_t value{};
    do {
        random_bytes(&value, sizeof(value));
    } while (value >= kUniformCodeLimit);
    auto text = std::to_string(value % kPairingCodeRange);
    return std::string(kPairingCodeDigits - text.size(), '0') + text;
}
inline bool equal_secret(const std::string& left, const std::string& right) {
    unsigned difference = static_cast<unsigned>(left.size() ^ right.size());
    for (std::size_t i = 0; i < std::max(left.size(), right.size()); ++i)
        difference |= static_cast<unsigned>((i < left.size() ? left[i] : 0) ^ (i < right.size() ? right[i] : 0));
    return difference == 0;
}

} // namespace agentluo::pairing_detail
