#pragma once
#include "audio_memory_budget.hpp"
#include <mutex>
#include <span>
#include <vector>

namespace agentluo::audio::detail {
class RecordingBuffer {
    std::mutex mutex_;
    AudioMemoryBudget::Reservation reservation_;
    std::vector<std::byte> pcm_;
    bool overflow_{};

  public:
    void begin(AudioMemoryBudget& budget, const MemoryLimits& limits);
    void append(std::span<const std::byte> bytes);
    std::vector<std::byte> finish();
    void reset();
};
}
