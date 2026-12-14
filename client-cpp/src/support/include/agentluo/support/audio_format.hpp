/**
 * 依赖标准字节与跨度类型，解析和生成 PCM16/WAV 数据并验证采样格式与对齐。
 */
#pragma once
#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <span>
#include <stdexcept>
#include <vector>

namespace agentluo::audio_format {
inline std::uint32_t le(std::span<const std::byte> b, std::size_t p, int n) {
    if (p + n > b.size())
        throw std::invalid_argument("truncated WAV");
    std::uint32_t v{};
    for (int i = 0; i < n; ++i)
        v |= std::uint32_t(std::to_integer<unsigned char>(b[p + i])) << (i * 8);
    return v;
}
inline void put(std::vector<std::byte>& b, std::size_t p, std::uint32_t v, int n) {
    for (int i = 0; i < n; ++i)
        b.at(p + i) = std::byte((v >> (i * 8)) & 255);
}
inline void validate(int rate, int channels, std::size_t size) {
    if (rate < 8000 || rate > 192000 || channels < 1 || channels > 8 || size % (channels * 2))
        throw std::invalid_argument("invalid PCM16 format/alignment");
}
struct Wav {
    int sample_rate{}, channels{}, bits_per_sample{};
    std::vector<std::byte> pcm;
};
// 流式 TTS 常用 0xffffffff 表示 data/RIFF 长度。仅读取实际存在的字节。
inline Wav parse(std::span<const std::byte> b) {
    if (b.size() < 12 || std::memcmp(b.data(), "RIFF", 4) || std::memcmp(b.data() + 8, "WAVE", 4))
        throw std::invalid_argument("expected RIFF/WAVE");
    Wav result;
    bool format = false;
    for (std::size_t p = 12; p + 8 <= b.size();) {
        const auto size = le(b, p + 4, 4);
        const auto start = p + 8;
        if (!std::memcmp(b.data() + p, "fmt ", 4)) {
            if (size < 16 || size > b.size() - start || le(b, start, 2) != 1)
                throw std::invalid_argument("WAV must be PCM16");
            result.channels = static_cast<int>(le(b, start + 2, 2));
            result.sample_rate = static_cast<int>(le(b, start + 4, 4));
            result.bits_per_sample = static_cast<int>(le(b, start + 14, 2));
            format = true;
        } else if (!std::memcmp(b.data() + p, "data", 4)) {
            if (!format || result.bits_per_sample != 16)
                throw std::invalid_argument("missing PCM16 fmt chunk");
            const auto count = size == UINT32_MAX ? b.size() - start : std::min<std::size_t>(size, b.size() - start);
            result.pcm.assign(b.begin() + start, b.begin() + start + count);
            validate(result.sample_rate, result.channels, result.pcm.size());
            return result;
        }
        if (size > b.size() - start)
            throw std::invalid_argument("truncated WAV chunk");
        p = start + size + (size & 1);
    }
    throw std::invalid_argument("missing WAV data chunk");
}
inline std::vector<std::byte> wav(std::span<const std::byte> pcm, int rate, int channels) {
    validate(rate, channels, pcm.size());
    if (pcm.size() > UINT32_MAX - 36)
        throw std::length_error("WAV too large");
    std::vector<std::byte> b(44 + pcm.size());
    std::memcpy(b.data(), "RIFF", 4);
    put(b, 4, static_cast<std::uint32_t>(36 + pcm.size()), 4);
    std::memcpy(b.data() + 8, "WAVEfmt ", 8);
    put(b, 16, 16, 4);
    put(b, 20, 1, 2);
    put(b, 22, channels, 2);
    put(b, 24, rate, 4);
    put(b, 28, rate * channels * 2, 4);
    put(b, 32, channels * 2, 2);
    put(b, 34, 16, 2);
    std::memcpy(b.data() + 36, "data", 4);
    put(b, 40, static_cast<std::uint32_t>(pcm.size()), 4);
    std::copy(pcm.begin(), pcm.end(), b.begin() + 44);
    return b;
}
}
