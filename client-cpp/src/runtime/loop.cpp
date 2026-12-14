/**
 * 依赖内核事件总线、模块管理器与 POSIX 线程信号接口，实现信号等待和自适应帧循环。
 */
#include <agentluo/contracts/system.hpp>
#include <agentluo/kernel/kernel_events.hpp>
#include "runtime.hpp"
#include <agentluo/kernel/module_manager.hpp>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <memory>
#include <mutex>
#include <thread>
#ifndef _WIN32
#include <pthread.h>
namespace agentluo::runtime {
#ifdef AGENTLUO_RUNTIME_LOOP_TESTING
// 仅独立回归构建启用，用屏障固定回调已进入而循环正在退出的时序。
namespace test {
void tick_ready(std::weak_ptr<void> state);
void sensor_entered();
}
#endif
namespace {
struct TickState {
    static constexpr int kActiveFrameMs = 16;
    std::mutex mutex;
    std::condition_variable wake;
    bool exiting{false};
    bool owner_pending{false};
    std::atomic<int> frame_ms{kActiveFrameMs};
};
}
void run_ticks(agentluo::ModuleManager& manager, agentluo::EventBus& events, const sigset_t& signals) {
    constexpr int kActiveFrameMs = TickState::kActiveFrameMs;
    // 注销不等待在途回调，因此回调与信号线程都按值持有同步状态。
    const auto state = std::make_shared<TickState>();
    std::thread waiter([state, signals] {
        int signal{};
        sigwait(&signals, &signal);
        {
            std::lock_guard lock(state->mutex);
            state->exiting = true;
        }
        state->wake.notify_all();
    });
    try {
        manager.set_owner_wake_callback([state] {
            {
                std::lock_guard lock(state->mutex);
                state->owner_pending = true;
            }
            state->wake.notify_one();
        });
        auto display_state = events.subscribe<agentluo::SensorEvent>([state](const auto& event) {
#ifdef AGENTLUO_RUNTIME_LOOP_TESTING
            test::sensor_entered();
#endif
            if (event.kind != "display.state" || !event.payload.is_object())
                return;
            const auto it = event.payload.find("frame_ms");
            if (it == event.payload.end() || !it->is_number_integer())
                return;
            const double value = it->template get<double>();
            if (value < kActiveFrameMs || value > 1000)
                return;
            state->frame_ms.store(it->template get<int>());
            state->wake.notify_all();
        });
        auto display_lifecycle = events.subscribe<agentluo::ModuleLifecycleEvent>([state](const auto& event) {
            if (event.module_id == "display_sdl2" && (event.state == "stopped" || event.state == "unloaded")) {
                state->frame_ms.store(kActiveFrameMs);
                state->wake.notify_all();
            }
        });
#ifdef AGENTLUO_RUNTIME_LOOP_TESTING
        test::tick_ready(state);
#endif
        auto last = std::chrono::steady_clock::now();
        std::unique_lock lock(state->mutex);
        while (!state->exiting) {
            if (!state->owner_pending && !manager.has_tick_modules()) {
                state->wake.wait(lock, [&] {
                    return state->exiting || state->owner_pending;
                });
                continue;
            }
            const auto interval = state->frame_ms.load();
            const auto deadline = last + std::chrono::milliseconds(interval);
            // 按活跃帧间隔轮询输入，避免空闲时等待整个低频帧。
            const auto input_deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(kActiveFrameMs);
            state->wake.wait_until(lock, std::min(deadline, input_deadline), [&] {
                return state->exiting || state->owner_pending || state->frame_ms.load() != interval;
            });
            if (state->exiting)
                break;
            const bool owner_pending = state->owner_pending;
            state->owner_pending = false;
            lock.unlock();
            if (interval > kActiveFrameMs)
                events.publish(agentluo::SensorEvent{"display.control", {{"action", "poll_input"}}});
            const auto now = std::chrono::steady_clock::now();
            if (owner_pending || state->frame_ms.load() != interval || now >= deadline) {
                manager.tick_all(std::chrono::duration<double>(now - last).count());
                last = now;
            }
            lock.lock();
        }
    } catch (...) {
        manager.set_owner_wake_callback({});
        pthread_kill(waiter.native_handle(), SIGTERM);
        waiter.join();
        throw;
    }
    manager.set_owner_wake_callback({});
    waiter.join();
}
}
#endif
