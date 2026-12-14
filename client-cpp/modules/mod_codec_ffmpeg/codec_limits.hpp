/**
 * 依赖：标准库大小类型；功能：集中声明编解码格式、采样率及容量限制，保持既有边界值。
 */
#pragma once
#include <cstddef>

namespace agentluo::codec::ffmpeg {
inline constexpr int kPcmSampleBytes = 2;
inline constexpr std::size_t kMaxAudioBytes = 64 * 1024 * 1024;
inline constexpr int kMinSampleRateHz = 8000;
inline constexpr int kMaxSampleRateHz = 192000;
inline constexpr int kMaxChannels = 8;
inline constexpr int kAacSampleRateHz = 44100;
inline constexpr int kAacBitRateBitsPerSecond = 64000;
inline constexpr int kAacChannels = 1;
inline constexpr int kMaxEncodeDurationSeconds = 120;
inline constexpr int kMinResampleCapacityFrames = 64;
inline constexpr int kMillisecondsPerSecond = 1000;
} // 命名空间 agentluo::codec::ffmpeg
