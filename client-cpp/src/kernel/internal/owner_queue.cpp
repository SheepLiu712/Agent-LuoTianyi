#include "owner_queue.hpp"
#include <utility>

namespace agentluo {
OwnerDispatcher::OwnerDispatcher(std::shared_ptr<detail::OwnerQueue> queue, ResourceIdentity identity)
    : queue_(std::move(queue)), identity_(std::move(identity)) {}
OwnerDispatchCode OwnerDispatcher::post(std::function<void()> task) const {
    return queue_->post(identity_, std::move(task));
}
namespace detail {
std::shared_ptr<OwnerDispatcher> OwnerQueue::dispatcher(ResourceIdentity identity) {
    return std::shared_ptr<OwnerDispatcher>(new OwnerDispatcher(shared_from_this(), std::move(identity)));
}
OwnerDispatchCode OwnerQueue::post(const ResourceIdentity& identity, std::function<void()> task) {
    if (!task)
        return OwnerDispatchCode::EmptyTask;
    Posted submitted{identity, std::move(task)};
    std::shared_ptr<const std::function<void()>> wake;
    {
        std::lock_guard lock(mutex_);
        if (closed_ || !identity.active())
            return OwnerDispatchCode::Closed;
        if (tasks_.size() >= OwnerDispatcher::kQueueCapacity)
            return OwnerDispatchCode::QueueFull;
        tasks_.push_back(std::move(submitted));
        wake = wake_;
    }
    if (wake) {
        try {
            (*wake)();
        } catch (...) {
            // The enqueue already committed. A notification failure must not cause a retry.
        }
    }
    return OwnerDispatchCode::Accepted;
}
void OwnerQueue::set_wake(std::function<void()> wake) {
    std::shared_ptr<const std::function<void()>> next;
    if (wake)
        next = std::make_shared<const std::function<void()>>(std::move(wake));
    std::lock_guard lock(mutex_);
    wake_.swap(next);
}
bool OwnerQueue::pending() const {
    std::lock_guard lock(mutex_);
    return !tasks_.empty();
}
void OwnerQueue::drain() {
    std::vector<Posted> batch;
    {
        std::lock_guard lock(mutex_);
        batch.swap(tasks_);
    }
    const auto generation = generation_;
    for (auto& item : batch) {
        if (generation != generation_)
            break;
        if (!item.identity.active())
            continue;
        ResourceScope scope(item.identity);
        item.task();
    }
}
void OwnerQueue::cancel(bool close) noexcept {
    ++generation_;
    std::vector<Posted> abandoned;
    std::shared_ptr<const std::function<void()>> wake;
    std::lock_guard lock(mutex_);
    if (close) {
        closed_ = true;
        wake.swap(wake_);
    }
    abandoned.swap(tasks_);
}
}
}
