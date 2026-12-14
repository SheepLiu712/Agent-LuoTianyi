#pragma once
#include <atomic>
#include <cstddef>
#include <memory>
#include <stdexcept>
#include <utility>

namespace agentluo {
class ByteLease {
    friend class ByteBudget;
    std::shared_ptr<std::atomic<std::size_t>> used_;
    std::size_t bytes_;

    ByteLease(std::shared_ptr<std::atomic<std::size_t>> used, std::size_t bytes)
        : used_(std::move(used)), bytes_(bytes) {}

  public:
    ByteLease(const ByteLease&) = delete;
    ByteLease& operator=(const ByteLease&) = delete;
    ByteLease(ByteLease&& other) noexcept
        : used_(std::move(other.used_)), bytes_(std::exchange(other.bytes_, 0)) {}
    ~ByteLease() {
        if (bytes_)
            used_->fetch_sub(bytes_, std::memory_order_relaxed);
    }
    std::size_t bytes() const noexcept { return bytes_; }
    void shrink(std::size_t retained) {
        if (retained > bytes_)
            throw std::invalid_argument("cannot grow a byte lease");
        if (retained < bytes_)
            used_->fetch_sub(bytes_ - retained, std::memory_order_relaxed);
        bytes_ = retained;
    }
};

class ByteBudget {
    const std::size_t limit_;
    std::shared_ptr<std::atomic<std::size_t>> used_ = std::make_shared<std::atomic<std::size_t>>(0);

  public:
    explicit ByteBudget(std::size_t limit) : limit_(limit) {}
    std::size_t limit() const noexcept { return limit_; }
    std::size_t used() const noexcept { return used_->load(std::memory_order_relaxed); }
    [[nodiscard]] ByteLease acquire(std::size_t bytes) const {
        auto current = used();
        do {
            if (bytes > limit_ - current)
                throw std::length_error("byte budget exceeded");
        } while (!used_->compare_exchange_weak(current, current + bytes, std::memory_order_relaxed));
        return ByteLease(used_, bytes);
    }
};
} // namespace agentluo
