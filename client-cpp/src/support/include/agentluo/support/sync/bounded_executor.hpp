/**
 * 依赖串行执行器；限制等待及正在执行的载荷，容量拒绝通过 future 返回。
 */
#pragma once
#include <cstddef>
#include <functional>
#include <future>
#include <stdexcept>
#include <utility>
#include <agentluo/support/async_service.hpp>

namespace agentluo::bounded {
template <class Result> std::future<Result> failure(std::exception_ptr error, ResourceIdentity identity) {
    std::packaged_task<Result()> task([error = std::move(error), identity = std::move(identity)]() -> Result {
        ResourceScope scope(identity);
        std::rethrow_exception(error);
    });
    auto result = task.get_future();
    task();
    return result;
}
class Executor {
    struct State {
        std::mutex mutex;
        std::size_t retained_bytes{};
    };
    std::shared_ptr<State> state_ = std::make_shared<State>();
    std::size_t limit_bytes_;
    ResourceIdentity identity_ = current_resource_identity();
    std::atomic<bool> stopped_{};
    ServiceExecutor executor_;
    struct Reservation {
        std::shared_ptr<State> state;
        std::size_t bytes;
        bool active{};
        Reservation(std::shared_ptr<State> owner, std::size_t retained) : state(std::move(owner)), bytes(retained) {
        }
        ~Reservation() {
            if (!active)
                return;
            std::lock_guard lock(state->mutex);
            state->retained_bytes -= bytes;
        }
        void resize(std::size_t retained, std::size_t limit) {
            std::lock_guard lock(state->mutex);
            if (retained > bytes) {
                const auto extra = retained - bytes;
                if (extra > limit - state->retained_bytes)
                    throw std::length_error("MEMORY_BUDGET_EXCEEDED: in-flight requests");
                state->retained_bytes += extra;
            } else {
                state->retained_bytes -= bytes - retained;
            }
            bytes = retained;
        }
    };

  public:
    explicit Executor(std::size_t limit_bytes) : limit_bytes_(limit_bytes) {
        if (!limit_bytes_)
            throw std::invalid_argument("invalid in-flight memory budget");
    }
    ~Executor() {
        stop();
    }
    void stop() {
        stopped_ = true;
        executor_.stop();
    }
    void require_running() const {
        if (stopped_.load())
            throw std::runtime_error("service stopped");
    }
    template <class Function>
    auto submit(Function function, std::size_t bytes = 1024, bool retain_result = false)
        -> std::future<std::invoke_result_t<Function>> {
        using Result = std::invoke_result_t<Function>;
        // 停机拒绝保持 ServiceExecutor 的同步契约，且优先于容量检查。
        if (stopped_.load())
            throw std::runtime_error("service stopped");
        try {
            auto reservation = std::make_shared<Reservation>(state_, bytes);
            {
                std::lock_guard lock(state_->mutex);
                if (bytes > limit_bytes_ - state_->retained_bytes)
                    throw std::length_error("MEMORY_BUDGET_EXCEEDED: in-flight requests");
                state_->retained_bytes += bytes;
                reservation->active = true;
            }
            return executor_.submit(
                [function = std::move(function),
                 reservation = std::move(reservation),
                 retain_result]() mutable -> Result {
                    // 即使调用抛错，也在执行结束时释放预算，不等待调用方销毁 future。
                    auto active_reservation = retain_result ? reservation : std::move(reservation);
                    auto active_function = std::move(function);
                    return active_function();
                },
                bytes);
        } catch (const std::runtime_error&) {
            // submit 与 stop 竞争时，底层执行器仍可能同步拒绝入队。
            throw;
        } catch (...) {
            return failure<Result>(std::current_exception(), identity_);
        }
    }
    // The task keeps its lease in the packaged-task shared state after success.
    // Growth is checked before allocations; exceptions release even if the caller
    // retains the failed future. Capturing only State/limit lets results outlive us.
    template <class Function>
    auto submit_dynamic(Function function, std::size_t initial_bytes = 1024)
        -> std::future<std::invoke_result_t<Function, const std::function<void(std::size_t)>&>> {
        using Result = std::invoke_result_t<Function, const std::function<void(std::size_t)>&>;
        if (stopped_.load())
            throw std::runtime_error("service stopped");
        try {
            auto reservation = std::make_shared<Reservation>(state_, initial_bytes);
            {
                std::lock_guard lock(state_->mutex);
                if (initial_bytes > limit_bytes_ - state_->retained_bytes)
                    throw std::length_error("MEMORY_BUDGET_EXCEEDED: in-flight requests");
                state_->retained_bytes += initial_bytes;
                reservation->active = true;
            }
            return executor_.submit(
                [limit = limit_bytes_, function = std::move(function), reservation]() mutable -> Result {
                    auto lease = [limit, reservation](std::size_t bytes) {
                        if (bytes > limit)
                            throw std::length_error("MEMORY_BUDGET_EXCEEDED: in-flight requests");
                        reservation->resize(std::max<std::size_t>(bytes, 1024), limit);
                    };
                    try {
                        auto active_function = std::move(function);
                        return active_function(lease);
                    } catch (...) {
                        reservation->resize(0, limit);
                        throw;
                    }
                },
                initial_bytes);
        } catch (const std::runtime_error&) {
            throw;
        } catch (...) {
            return failure<Result>(std::current_exception(), identity_);
        }
    }
};
} // 命名空间 agentluo::bounded
