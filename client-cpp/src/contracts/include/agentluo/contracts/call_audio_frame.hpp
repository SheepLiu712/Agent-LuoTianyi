/**
 * 依赖标准字节与跨度类型，编码和验证 AgentLuo 通话音频二进制帧。
 */
#pragma once
#include <cstddef>
#include <cstdint>
#include <span>
#include <stdexcept>
#include <vector>

namespace agentluo {
struct CallAudioFrame {
    std::uint8_t version{1}, route{2}, flags{};
    std::uint32_t stream_id{}, seq{};
    std::vector<std::byte> pcm;
    bool is_final() const {
        return flags == 1;
    }
};
// 仅负责线上帧编解码：此处 route=1 (CHAT) 和 route=2 (CALL) 均有效。
// 通话传输还会强制校验方向及 route=2。
class CallAudioFrameCodec {
    static std::uint32_t read(std::span<const std::byte> b, std::size_t at) {
        std::uint32_t value{};
        for (std::size_t i = 0; i < 4; ++i)
            value = (value << 8) | std::to_integer<std::uint8_t>(b[at + i]);
        return value;
    }
    static void put(std::vector<std::byte>& b, std::size_t at, std::uint32_t value) {
        for (int i = 3; i >= 0; --i) {
            b[at + i] = std::byte(value & 255);
            value >>= 8;
        }
    }
    static void validate(const CallAudioFrame& f, std::size_t length) {
        if (f.version != 1 || (f.route != 1 && f.route != 2) || f.flags > 1 || !f.seq || length < 2 || length > 16384 ||
            length % 2)
            throw std::invalid_argument("invalid call audio header/payload");
    }

  public:
    static constexpr std::size_t header_size = 15;
    static std::vector<std::byte> encode(const CallAudioFrame& f) {
        validate(f, f.pcm.size());
        std::vector<std::byte> out(header_size + f.pcm.size());
        out[0] = std::byte(f.version);
        out[1] = std::byte(f.route);
        out[2] = std::byte(f.flags);
        put(out, 3, f.stream_id);
        put(out, 7, f.seq);
        put(out, 11, static_cast<std::uint32_t>(f.pcm.size()));
        for (std::size_t i = 0; i < f.pcm.size(); ++i)
            out[header_size + i] = f.pcm[i];
        return out;
    }
    static CallAudioFrame decode(std::span<const std::byte> wire) {
        if (wire.size() < header_size)
            throw std::invalid_argument("truncated call audio header");
        CallAudioFrame f;
        f.version = std::to_integer<std::uint8_t>(wire[0]);
        f.route = std::to_integer<std::uint8_t>(wire[1]);
        f.flags = std::to_integer<std::uint8_t>(wire[2]);
        f.stream_id = read(wire, 3);
        f.seq = read(wire, 7);
        const auto length = read(wire, 11);
        validate(f, length);
        if (length != wire.size() - header_size)
            throw std::invalid_argument("call audio payload length mismatch");
        f.pcm.assign(wire.begin() + header_size, wire.end());
        return f;
    }
};
}
