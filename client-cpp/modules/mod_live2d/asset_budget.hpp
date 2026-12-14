/** CPU model assets only; texture/decode/upload memory has a separate budget. */
#pragma once
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <string>
#include <cstdint>
#include <limits>
#include <new>
#include <stdexcept>
#include <string_view>
#include <utility>

namespace agentluo::live2d_detail {
class AssetBudgetError final : public std::length_error {
  public:
    AssetBudgetError(std::string_view asset, std::uint64_t requested, std::uint64_t remaining)
        : std::length_error("Cubism asset_budget_exceeded: " + std::string(asset) + " requested " +
                            std::to_string(requested) + " bytes, remaining " + std::to_string(remaining) + " bytes") {
    }
};
struct AssetLimits {
    // A 16 MiB CPU allowance alongside the independent 32 MiB texture peak is
    // deliberately below desktop sizes. Larger models require explicit opt-in.
    static constexpr std::uint64_t kDefaultTotalBytes = 16 * 1024 * 1024;
    static constexpr std::uint64_t kCeilingBytes = 64 * 1024 * 1024;
    static constexpr std::size_t kJsonFileBytes = 256 * 1024;
    std::uint64_t total_bytes{kDefaultTotalBytes};
    explicit AssetLimits(const Json& config = Json::object()) {
        const auto found = config.find("cubism_asset_total_bytes");
        if (found == config.end())
            return;
        if (!found->is_number_integer() || (!found->is_number_unsigned() && found->get<std::int64_t>() <= 0))
            throw std::invalid_argument("cubism_asset_total_bytes must be a positive integer in bytes");
        total_bytes = found->get<std::uint64_t>();
        if (!total_bytes || total_bytes > kCeilingBytes)
            throw std::invalid_argument("cubism_asset_total_bytes must be 1..67108864 bytes (64 MiB)");
    }
};
class AssetBudget {
    std::uint64_t limit_, used_{};

  public:
    explicit AssetBudget(const AssetLimits& limits = AssetLimits{}) : limit_(limits.total_bytes) {
        if (!limit_ || limit_ > AssetLimits::kCeilingBytes)
            throw std::invalid_argument("invalid Cubism total asset budget in bytes");
    }
    AssetBudget(const AssetBudget&) = delete;
    AssetBudget& operator=(const AssetBudget&) = delete;
    std::uint64_t used_bytes() const noexcept {
        return used_;
    }
    std::uint64_t remaining_bytes() const noexcept {
        return limit_ - used_;
    }
    void check(std::uint64_t bytes, std::string_view asset) const {
        if (bytes > remaining_bytes())
            throw AssetBudgetError(asset, bytes, remaining_bytes());
    }
    // Includes map node, allocator overhead, value and string capacity slack.
    // This is a conservative admission cost, not a measurement of process RSS.
    static std::uint64_t entry_bytes(std::size_t name_bytes) {
        if (name_bytes > (std::numeric_limits<std::uint64_t>::max() - 256) / 2)
            throw AssetBudgetError("metadata", name_bytes, 0);
        return 256 + 2 * static_cast<std::uint64_t>(name_bytes);
    }
    class Reservation {
        // Non-owning ledger: the budget must outlive every reservation/buffer.
        // Cubism5Renderer declares its budget before all asset-owning members.
        AssetBudget* budget_{};
        std::uint64_t bytes_{};
      public:
        Reservation() = default;
        Reservation(AssetBudget& budget, std::uint64_t bytes, std::string_view asset) {
            budget.check(bytes, asset);
            budget.used_ += bytes;
            budget_ = &budget;
            bytes_ = bytes;
        }
        Reservation(const Reservation&) = delete;
        Reservation& operator=(const Reservation&) = delete;
        Reservation(Reservation&& other) noexcept
            : budget_(std::exchange(other.budget_, nullptr)), bytes_(other.bytes_) {
        }
        Reservation& operator=(Reservation&& other) noexcept {
            if (this != &other) {
                if (budget_)
                    budget_->used_ -= bytes_;
                budget_ = std::exchange(other.budget_, nullptr);
                bytes_ = other.bytes_;
            }
            return *this;
        }
        ~Reservation() {
            if (budget_)
                budget_->used_ -= bytes_;
        }
        // Resident JSON/metadata live until the whole renderer is destroyed.
        void retain() noexcept {
            budget_ = nullptr;
        }
    };
    Reservation reserve(std::uint64_t bytes, std::string_view asset) {
        return Reservation(*this, bytes, asset);
    }
};

class AlignedBuffer {
    AssetBudget::Reservation reservation_;
    void* memory_{};
    std::size_t alignment_{};

  public:
    AlignedBuffer() = default;
    AlignedBuffer(const AlignedBuffer&) = delete;
    AlignedBuffer& operator=(const AlignedBuffer&) = delete;
    ~AlignedBuffer() {
        if (memory_)
            ::operator delete(memory_, std::align_val_t(alignment_));
    }
    void* data() const noexcept {
        return memory_;
    }
    void allocate(AssetBudget& budget, std::size_t size, std::size_t align, std::string_view asset) {
        if (memory_ || !size || !align || (align & (align - 1)))
            throw std::invalid_argument("invalid Cubism aligned allocation");
        // The aggregate budget is also the single-allocation limit. Include
        // alignment/allocator slack, and reserve before calling operator new.
        budget.check(size, asset);
        budget.check(align, asset);
        auto reservation = budget.reserve(static_cast<std::uint64_t>(size) + align + 64, asset);
        auto* memory = ::operator new(size, std::align_val_t(align));
        alignment_ = align;
        memory_ = memory;
        // Reservation has no throwing operations after successful allocation.
        reservation_ = std::move(reservation);
    }
};
} // namespace agentluo::live2d_detail
