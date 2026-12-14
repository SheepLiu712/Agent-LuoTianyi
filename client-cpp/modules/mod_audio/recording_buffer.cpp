#include "recording_buffer.hpp"
#include <algorithm>

namespace agentluo::audio::detail {
// Control operations run after the backend has joined all capture callbacks.
void RecordingBuffer::begin(AudioMemoryBudget& budget, const MemoryLimits& limits) {
    reset();
    const auto available = budget.available();
    if (available <= limits.playback_bytes)
        throw std::length_error("MEMORY_BUDGET_EXCEEDED: recording reservation");
    AudioMemoryBudget::Reservation reservation(budget, std::min(limits.recording_bytes, available - limits.playback_bytes));
    pcm_.reserve(reservation.size());
    reservation_ = std::move(reservation);
}

void RecordingBuffer::append(std::span<const std::byte> bytes) {
    std::lock_guard lock(mutex_);
    if (overflow_)
        return;
    if (bytes.size() > reservation_.size() - pcm_.size()) {
        overflow_ = true;
        throw std::length_error("MEMORY_BUDGET_EXCEEDED: recording limit reached");
    }
    pcm_.insert(pcm_.end(), bytes.begin(), bytes.end());
}

std::vector<std::byte> RecordingBuffer::finish() {
    if (overflow_) {
        reset();
        throw std::length_error("MEMORY_BUDGET_EXCEEDED: recording overflow");
    }
    reservation_ = {};
    return std::exchange(pcm_, {});
}

void RecordingBuffer::reset() {
    std::vector<std::byte>().swap(pcm_);
    reservation_ = {};
    overflow_ = false;
}
}
