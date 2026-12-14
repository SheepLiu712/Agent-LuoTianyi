#include <cstddef>
#include <functional>
#include <agentluo/kernel/pinned_task_executor.hpp>
#include <agentluo/kernel/resource_scope.hpp>
#include <algorithm>
#include <condition_variable>
#include <memory>
#include <mutex>
#include <thread>
#include <utility>
#include <vector>

namespace agentluo {
namespace {
struct Job {
    ResourceIdentity identity;
    std::function<void()> task;
    std::thread thread;
    bool finished = false; // protected by Workers::mutex_
};

class Workers {
    static constexpr std::size_t kLimit = 32;
    std::mutex mutex_;
    std::condition_variable changed_;
    std::vector<std::unique_ptr<Job>> jobs_;
    std::size_t active_ = 0; // includes the job currently being joined

    void reap() {
        for (;;) {
            std::unique_ptr<Job> completed;
            {
                std::unique_lock lock(mutex_);
                changed_.wait(lock, [&] {
                    return std::any_of(jobs_.begin(), jobs_.end(), [](const auto& job) {
                        return job->finished;
                    });
                });
                auto it = std::find_if(jobs_.begin(), jobs_.end(), [](const auto& job) {
                    return job->finished;
                });
                completed = std::move(*it);
                jobs_.erase(it);
            }
            // A completion flag is insufficient: std::thread's callable and
            // thread_local destructors can still execute module code. Join from
            // the kernel, then destroy the DSO's type-erased callable, THEN drop
            // its library reference. ModuleManager collects retired libraries.
            completed->thread.join();
            completed->task = nullptr;
            completed->identity = {};
            {
                std::lock_guard lock(mutex_);
                --active_;
            }
        }
    }

  public:
    Workers() {
        jobs_.reserve(kLimit);
        std::thread([this] { reap(); }).detach();
    }
    bool start(std::function<void()> task) {
        auto job = std::make_unique<Job>();
        job->identity = current_resource_identity();
#if AGENTLUO_DYNAMIC_MODULES
        // Never run module code on an unpinned background thread.
        if (!job->identity.library)
            return false;
#endif
        job->task = std::move(task);
        std::lock_guard lock(mutex_);
        if (active_ >= kLimit)
            return false;
        auto* running = job.get();
        jobs_.push_back(std::move(job));
        ++active_;
        try {
            running->thread = std::thread([this, running] {
                {
                    ResourceScope scope(running->identity);
                    // No module exception object may outlive the library pin.
                    try {
                        running->task();
                    } catch (...) {
                    }
                }
                {
                    std::lock_guard finished_lock(mutex_);
                    running->finished = true;
                }
                changed_.notify_one();
            });
        } catch (...) {
            jobs_.pop_back();
            --active_;
            throw;
        }
        return true;
    }
};

Workers& workers() {
    // Process-lifetime infrastructure, like ModuleManager's retired handles.
    // No static destructor joins a blocking job at host exit.
    // The host links kernel for its entire lifetime, including this reaper.
    static auto* value = new Workers;
    return *value;
}
}

bool start_pinned_task(std::function<void()> task) {
    return task && workers().start(std::move(task));
}
}
