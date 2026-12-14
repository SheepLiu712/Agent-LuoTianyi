/**
 * 依赖配置类型；按设备音频形状给出低内存默认值，所有配置均有明确字节上限。
 */
#pragma once
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <stdexcept>
#include <string>

namespace agentluo::audio::detail {
struct MemoryLimits {
    std::size_t total_bytes, playback_bytes, recording_bytes, virtual_bytes;
    static constexpr std::size_t kScratchBytes = 512 * 1024;
    static constexpr std::size_t kChunkBytes = 64 * 1024;
    explicit MemoryLimits(const Json& config) {
        const auto profile = config.value("memory_profile", std::string{"auto"});
        const bool minimal =
            profile == "minimal" || (profile == "auto" && config.value("playback_sample_rate", 48000) <= 16000 &&
                                     config.value("playback_channels", 2) == 1);
        if (profile != "auto" && profile != "minimal" && profile != "voice" && profile != "desktop")
            throw std::invalid_argument("invalid audio memory profile");
        total_bytes = config.value("max_audio_bytes", std::size_t{minimal ? 2u : 4u} * 1024 * 1024);
        playback_bytes = config.value("max_playback_bytes", std::size_t{minimal ? 256u : 512u} * 1024);
        recording_bytes = config.value("max_recording_bytes", std::size_t{minimal ? 1024u : 2560u} * 1024);
        virtual_bytes = config.value("max_virtual_capture_bytes", std::size_t{minimal ? 64u : 128u} * 1024);
        if (total_bytes < kScratchBytes || total_bytes > 16 * 1024 * 1024 || !playback_bytes ||
            playback_bytes > total_bytes - kScratchBytes || !recording_bytes ||
            recording_bytes > total_bytes - kScratchBytes || virtual_bytes > 1024 * 1024 || virtual_bytes % 16)
            throw std::invalid_argument("invalid audio memory limits");
        const auto diagnostic_bytes = config.value("backend", "alsa") == "virtual" ? 3 * virtual_bytes + 128 : 0;
        if (diagnostic_bytes > total_bytes - kScratchBytes ||
            playback_bytes > total_bytes - kScratchBytes - diagnostic_bytes ||
            recording_bytes > total_bytes - kScratchBytes - diagnostic_bytes - playback_bytes)
            throw std::invalid_argument("audio memory limits do not leave playback/recording scratch capacity");
    }
};
} // 命名空间 agentluo::audio::detail
