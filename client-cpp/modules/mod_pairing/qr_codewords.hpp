/**
 * 依赖标准库容器，实现配对二维码的字节编码、GF(256) 乘法与 Reed-Solomon 校验字。
 */
#pragma once

#include <cstddef>
#include <array>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

namespace agentluo::pairing_detail {
inline constexpr int kQrDataWords = 55;
inline constexpr int kQrParityWords = 15;
inline constexpr std::size_t kQrTextCapacityBytes = 53;

inline unsigned char multiply_gf256(unsigned char left, unsigned char right) {
    unsigned result = 0;
    unsigned value = left;
    for (int i = 0; i < 8; ++i) {
        if ((right >> i) & 1)
            result ^= value;
        value <<= 1;
        if (value & 256)
            value ^= 0x11d;
    }
    return static_cast<unsigned char>(result);
}

inline void append_qr_bits(std::vector<bool>& bits, unsigned value, int count) {
    for (int i = count - 1; i >= 0; --i)
        bits.push_back(((value >> i) & 1) != 0);
}

inline std::vector<unsigned char> qr_data_words(const std::string& text) {
    if (text.size() > kQrTextCapacityBytes)
        throw std::length_error("pairing QR URL too long");
    std::vector<bool> bits;
    append_qr_bits(bits, 4, 4);
    append_qr_bits(bits, static_cast<unsigned>(text.size()), 8);
    for (unsigned char character : text)
        append_qr_bits(bits, character, 8);
    append_qr_bits(bits, 0, 4);
    while (bits.size() % 8)
        bits.push_back(false);

    std::vector<unsigned char> data;
    for (std::size_t i = 0; i < bits.size(); i += 8) {
        unsigned char value = 0;
        for (int j = 0; j < 8; ++j)
            value = static_cast<unsigned char>((value << 1) | bits[i + j]);
        data.push_back(value);
    }
    for (bool odd = false; data.size() < kQrDataWords; odd = !odd)
        data.push_back(odd ? 0x11 : 0xec);
    return data;
}

inline std::vector<unsigned char> qr_codewords(const std::string& text) {
    auto data = qr_data_words(text);
    std::vector<unsigned char> divisor{1};
    unsigned char root = 1;
    for (int i = 0; i < kQrParityWords; ++i) {
        std::vector<unsigned char> next(divisor.size() + 1);
        for (std::size_t j = 0; j < divisor.size(); ++j) {
            next[j] ^= divisor[j];
            next[j + 1] ^= multiply_gf256(divisor[j], root);
        }
        divisor = std::move(next);
        root = multiply_gf256(root, 2);
    }

    std::array<unsigned char, kQrParityWords> remainder{};
    for (auto byte : data) {
        const auto factor = static_cast<unsigned char>(byte ^ remainder[0]);
        for (int j = 0; j < kQrParityWords - 1; ++j)
            remainder[j] = remainder[j + 1];
        remainder.back() = 0;
        for (int j = 0; j < kQrParityWords; ++j)
            remainder[j] ^= multiply_gf256(divisor[j + 1], factor);
    }
    data.insert(data.end(), remainder.begin(), remainder.end());
    return data;
}
} // namespace agentluo::pairing_detail
