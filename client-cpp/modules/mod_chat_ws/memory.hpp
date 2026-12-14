/**
 * 聊天流的共享字节预算：计入容器实际分配、扩容时的新旧副本和正在处理的入站任务。
 */
#pragma once
#include <agentluo/support/audio_format.hpp>
#include <algorithm>
#include <atomic>
#include <cstddef>
#include <cstring>
#include <memory_resource>
#include <new>
#include <span>
#include <stdexcept>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace agentluo::chat::detail::memory {
class Budget final : public std::pmr::memory_resource {
    const std::size_t limit_;
    std::atomic<std::size_t> used_{};
    std::atomic<std::size_t> peak_{};
    // 为每次分配保守预留分配器元数据，不能把节点载荷字节当作实际占用。
    static constexpr std::size_t kAllocationOverhead = 64;
    void* do_allocate(std::size_t bytes, std::size_t alignment) override {
        if (bytes > limit_ || kAllocationOverhead > limit_ - bytes)
            throw std::bad_alloc();
        try {
            acquire(bytes + kAllocationOverhead);
        } catch (const std::length_error&) {
            throw std::bad_alloc();
        }
        try {
            return std::pmr::new_delete_resource()->allocate(bytes, alignment);
        } catch (...) {
            release(bytes + kAllocationOverhead);
            throw;
        }
    }
    void do_deallocate(void* pointer, std::size_t bytes, std::size_t alignment) override {
        std::pmr::new_delete_resource()->deallocate(pointer, bytes, alignment);
        release(bytes + kAllocationOverhead);
    }
    bool do_is_equal(const std::pmr::memory_resource& other) const noexcept override {
        return this == &other;
    }

  public:
    explicit Budget(std::size_t limit) : limit_(limit) {
    }
    void acquire(std::size_t bytes) {
        auto used = used_.load();
        do {
            if (bytes > limit_ - used)
                throw std::length_error("chat working memory budget exceeded");
        } while (!used_.compare_exchange_weak(used, used + bytes));
        auto peak = peak_.load();
        while (peak < used + bytes && !peak_.compare_exchange_weak(peak, used + bytes)) {
        }
    }
    void release(std::size_t bytes) noexcept {
        used_.fetch_sub(bytes);
    }
    std::size_t used() const noexcept {
        return used_.load();
    }
    std::size_t peak() const noexcept {
        return peak_.load();
    }
    std::size_t limit() const noexcept {
        return limit_;
    }
};
class Reservation {
    Budget* budget_{};
    std::size_t bytes_{};

  public:
    Reservation() = default;
    Reservation(Budget& budget, std::size_t bytes) : budget_(&budget), bytes_(bytes) {
        budget.acquire(bytes);
    }
    Reservation(const Reservation&) = delete;
    Reservation& operator=(const Reservation&) = delete;
    Reservation(Reservation&& other) noexcept {
        swap(other);
    }
    Reservation& operator=(Reservation&& other) noexcept {
        Reservation moved(std::move(other));
        swap(moved);
        return *this;
    }
    ~Reservation() {
        if (budget_)
            budget_->release(bytes_);
    }
    void swap(Reservation& other) noexcept {
        std::swap(budget_, other.budget_);
        std::swap(bytes_, other.bytes_);
    }
    void extend(std::size_t bytes) {
        budget_->acquire(bytes);
        bytes_ += bytes;
    }
};

struct OwnedWav {
    Reservation allocation;
    std::vector<std::byte> bytes;
};

// 使用服务契约的标准 vector；从首包保留 WAV 头，最终直接转移给 store_media。
class WavBuffer {
    Budget& budget_;
    Reservation allocation_;
    std::vector<std::byte> bytes_;

  public:
    explicit WavBuffer(Budget& budget) : budget_(budget) {
    }
    std::span<const std::byte> pcm() const noexcept {
        return bytes_.empty() ? std::span<const std::byte>{} : std::span<const std::byte>(bytes_).subspan(44);
    }
    void clear() noexcept {
        std::vector<std::byte>().swap(bytes_);
        allocation_ = Reservation{};
    }
    void append(std::span<const std::byte> pcm) {
        const auto old_size = bytes_.empty() ? 44 : bytes_.size();
        if (pcm.size() > budget_.limit() || old_size > budget_.limit() - pcm.size())
            throw std::length_error("TTS buffer limit exceeded");
        const auto needed = old_size + pcm.size();
        if (needed > bytes_.capacity()) {
            auto capacity = std::max(needed, std::min(budget_.limit(), bytes_.capacity() * 2));
            // 新旧缓冲共存期间也必须能获准；预算不足时尝试精确容量。
            if (capacity + 64 > budget_.limit() - budget_.used())
                capacity = needed;
            Reservation replacement_allocation(budget_, capacity + 64);
            std::vector<std::byte> replacement(capacity);
            // Linux 标准库按构造长度分配；额外容量仍显式计入，不隐瞒 capacity。
            replacement_allocation.extend(replacement.capacity() - capacity);
            std::copy(bytes_.begin(), bytes_.end(), replacement.begin());
            replacement.resize(old_size);
            bytes_.swap(replacement);
            allocation_.swap(replacement_allocation);
        }
        bytes_.resize(needed);
        std::copy(pcm.begin(), pcm.end(), bytes_.begin() + old_size);
    }
    OwnedWav take_wav(int rate, int channels) {
        audio_format::validate(rate, channels, pcm().size());
        if (bytes_.empty())
            append({});
        std::memcpy(bytes_.data(), "RIFF", 4);
        audio_format::put(bytes_, 4, static_cast<std::uint32_t>(bytes_.size() - 8), 4);
        std::memcpy(bytes_.data() + 8, "WAVEfmt ", 8);
        audio_format::put(bytes_, 16, 16, 4);
        audio_format::put(bytes_, 20, 1, 2);
        audio_format::put(bytes_, 22, channels, 2);
        audio_format::put(bytes_, 24, rate, 4);
        audio_format::put(bytes_, 28, rate * channels * 2, 4);
        audio_format::put(bytes_, 32, channels * 2, 2);
        audio_format::put(bytes_, 34, 16, 2);
        std::memcpy(bytes_.data() + 36, "data", 4);
        audio_format::put(bytes_, 40, static_cast<std::uint32_t>(bytes_.size() - 44), 4);
        return {std::move(allocation_), std::move(bytes_)};
    }
};
struct TextLess {
    using is_transparent = void;
    bool operator()(std::string_view left, std::string_view right) const noexcept {
        return left < right;
    }
};
} // 命名空间 agentluo::chat::detail::memory
