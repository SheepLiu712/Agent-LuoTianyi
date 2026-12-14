#pragma once
#include <agentluo/kernel/resource_scope.hpp>
#include <functional>
#include <memory>

namespace agentluo {
namespace detail { class OwnerQueue; }
enum class OwnerDispatchCode { Accepted, EmptyTask, QueueFull, Closed };
class OwnerDispatcher final {
  public:
    static constexpr std::size_t kQueueCapacity = 1024;
    OwnerDispatchCode post(std::function<void()> task) const;

  private:
    friend class detail::OwnerQueue;
    OwnerDispatcher(std::shared_ptr<detail::OwnerQueue>, ResourceIdentity);
    std::shared_ptr<detail::OwnerQueue> queue_;
    ResourceIdentity identity_;
};
}
