#pragma once
#include <agentluo/kernel/owner_dispatcher.hpp>
#include <cstdint>
#include <mutex>
#include <vector>

namespace agentluo::detail {
class OwnerQueue final : public std::enable_shared_from_this<OwnerQueue> {
  public:
    std::shared_ptr<OwnerDispatcher> dispatcher(ResourceIdentity identity);
    OwnerDispatchCode post(const ResourceIdentity&, std::function<void()> task);
    void set_wake(std::function<void()> wake);
    bool pending() const;
    void drain();
    void cancel(bool close = false) noexcept;

  private:
    struct Posted {
        ResourceIdentity identity; // Destroy the callable before releasing its DSO.
        std::function<void()> task;
    };
    mutable std::mutex mutex_;
    bool closed_{};
    std::shared_ptr<const std::function<void()>> wake_;
    std::vector<Posted> tasks_;
    std::uint64_t generation_{}; // Only the owner drains or cancels a batch.
};
}
