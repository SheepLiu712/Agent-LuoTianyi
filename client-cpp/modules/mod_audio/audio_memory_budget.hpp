#pragma once
#include "memory_limits.hpp"
#include <atomic>
#include <utility>

namespace agentluo::audio::detail {
class AudioMemoryBudget {
    const std::size_t limit_;
    std::atomic<std::size_t> used_{MemoryLimits::kScratchBytes};

  public:
    explicit AudioMemoryBudget(const MemoryLimits& limits) : limit_(limits.total_bytes) {
    }
    std::size_t available() const {
        return limit_ - used_.load();
    }
    class Reservation {
        AudioMemoryBudget* budget_{};
        std::size_t bytes_{};

      public:
        Reservation() = default;
        Reservation(AudioMemoryBudget& budget, std::size_t bytes) : budget_(&budget), bytes_(bytes) {
            auto used = budget.used_.load();
            do {
                if (bytes > budget.limit_ - used)
                    throw std::length_error("MEMORY_BUDGET_EXCEEDED: audio retained bytes");
            } while (!budget.used_.compare_exchange_weak(used, used + bytes));
        }
        Reservation(const Reservation&) = delete;
        Reservation(Reservation&& other) noexcept : budget_(std::exchange(other.budget_, nullptr)), bytes_(other.bytes_) {
        }
        Reservation& operator=(Reservation other) noexcept {
            std::swap(budget_, other.budget_);
            std::swap(bytes_, other.bytes_);
            return *this;
        }
        ~Reservation() {
            if (budget_)
                budget_->used_ -= bytes_;
        }
        std::size_t size() const {
            return bytes_;
        }
    };
};
}
