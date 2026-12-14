/**
 * 依赖资源身份与标准线程队列，为每项服务提供带 DSO 生命周期保护的串行异步执行器。
 */
#pragma once
#include <cstddef>
#include <string>
#include <agentluo/kernel/resource_scope.hpp>
#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <deque>
#include <functional>
#include <future>
#include <memory>
#include <mutex>
#include <agentluo/support/json_budget.hpp>
#include <stdexcept>
#include <thread>
#include <type_traits>
#include <utility>

namespace agentluo {
inline std::size_t estimate_retained_json_bytes(const nlohmann::json& value,
                                                std::size_t limit = 12 * 1024 * 1024) noexcept {
    return estimate_json_bytes(value, limit, {.charge_capacity = false});
}
// 每项服务一个工作线程。stop 排空已接受的操作并等待线程退出，然后才能拆卸模块。
class ServiceExecutor {
    struct QueuedTask {
        std::function<void()> run;
        std::size_t bytes;
    };
    std::mutex mutex_;
    std::condition_variable ready_;
    std::deque<QueuedTask> queue_;
    std::size_t queued_bytes_{};
    bool stopped_{};
    ResourceIdentity identity_ = current_resource_identity();
    std::thread worker_;

  public:
    static constexpr std::size_t kMaxQueuedTasks = 16;
    static constexpr std::size_t kMaxQueuedBytes = 12 * 1024 * 1024;
    static constexpr std::size_t kEstimatedTaskOverheadBytes = 1024;
    ServiceExecutor()
        : worker_([this] {
              ResourceScope scope(identity_);
              for (;;) {
                  std::function<void()> task;
                  {
                      std::unique_lock lock(mutex_);
                      ready_.wait(lock, [&] {
                          return stopped_ || !queue_.empty();
                      });
                      if (queue_.empty())
                          return;
                      queued_bytes_ -= queue_.front().bytes;
                      task = std::move(queue_.front().run);
                      queue_.pop_front();
                  }
                  task();
              }
          }) {
    }
    ~ServiceExecutor() {
        stop();
    }
    void stop(bool cancel_pending = false) {
        std::deque<QueuedTask> cancelled;
        {
            std::lock_guard lock(mutex_);
            stopped_ = true;
            if (cancel_pending) {
                cancelled.swap(queue_);
                queued_bytes_ = 0;
            }
        }
        // 锁外销毁 packaged_task，未开始任务的 future 得到 broken_promise。
        cancelled.clear();
        ready_.notify_all();
        if (worker_.joinable())
            worker_.join();
    }
    template <class F>
    auto submit(F fn, std::size_t payload_bytes = kEstimatedTaskOverheadBytes) -> std::future<std::invoke_result_t<F>> {
        using R = std::invoke_result_t<F>;
        if (payload_bytes > kMaxQueuedBytes - kEstimatedTaskOverheadBytes)
            throw std::length_error("service request exceeds queue memory budget");
        payload_bytes += kEstimatedTaskOverheadBytes;
        // 保持 DSO 驻留，直到 future 的共享状态及其可调用对象均已销毁。
        auto task =
            std::make_shared<std::packaged_task<R()>>([identity = identity_, fn = std::move(fn)]() mutable -> R {
                ResourceScope scope(identity);
                return fn();
            });
        auto result = task->get_future();
        {
            std::lock_guard lock(mutex_);
            if (stopped_)
                throw std::runtime_error("service stopped");
            if (queue_.size() >= kMaxQueuedTasks || payload_bytes > kMaxQueuedBytes - queued_bytes_)
                throw std::length_error("service queue full");
            queue_.push_back({[task] {
                                  (*task)();
                              },
                              payload_bytes});
            queued_bytes_ += payload_bytes;
        }
        ready_.notify_one();
        return result;
    }
};
}
