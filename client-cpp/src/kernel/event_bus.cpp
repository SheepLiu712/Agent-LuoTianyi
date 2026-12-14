/**
 * 依赖内核事件订阅、资源作用域与日志接口，实现线程安全的事件发布和订阅者静默等待。
 */
#include <functional>
#include <string>
#include <utility>
#include <vector>
#include "internal/event_callback_guard.hpp"
#include <agentluo/kernel/event_bus.hpp>
#include <agentluo/kernel/logger.hpp>
#include <algorithm>
#include <stdexcept>
namespace agentluo {
namespace {
struct CallbackFrame;
thread_local CallbackFrame* callback_frame{};
struct CallbackFrame {
    const std::string& owner;
    CallbackFrame* previous = callback_frame;
    explicit CallbackFrame(const std::string& value) noexcept : owner(value) {
        callback_frame = this;
    }
    ~CallbackFrame() {
        callback_frame = previous;
    }
};
}
bool detail::event_callback_active() noexcept {
    return callback_frame != nullptr;
}
EventBus::EventBus() : state_(std::make_shared<State>()) {
}
EventBus::Subscription EventBus::subscribe_erased(const std::string& id,
                                                  std::function<void(std::shared_ptr<const void>)> callback) {
    auto slot = std::make_shared<Slot>();
    slot->identity = current_resource_identity();
    slot->callback = std::move(callback);
    std::lock_guard lock(state_->mutex);
    auto& entries = state_->slots[id];
    std::erase_if(entries, [](const auto& p) {
        return p.expired();
    });
    entries.push_back(slot);
    return Subscription(std::move(slot));
}
void EventBus::publish_erased(const std::string& id, std::shared_ptr<const void> event) {
    std::vector<std::shared_ptr<Slot>> callbacks;
    {
        std::lock_guard lock(state_->mutex);
        auto it = state_->slots.find(id);
        if (it == state_->slots.end())
            return;
        for (auto& weak : it->second)
            if (auto slot = weak.lock())
                callbacks.push_back(std::move(slot));
        std::erase_if(it->second, [](const auto& p) {
            return p.expired();
        });
    }
    for (auto& slot : callbacks) {
        {
            std::lock_guard lock(slot->execution_mutex);
            if (!slot->active.load())
                continue;
            ++slot->in_flight;
        }
        // 即使资源身份复制或日志记录抛出异常，也必须唤醒等待卸载的线程。
        struct Execution {
            Slot& slot;
            ~Execution() {
                std::lock_guard lock(slot.execution_mutex);
                if (--slot.in_flight == 0)
                    slot.quiescent.notify_all();
            }
        } execution{*slot};
        {
            ResourceScope scope(slot->identity);
            CallbackFrame frame(slot->identity.owner);
            try {
                slot->callback(event);
            } catch (const std::exception& e) {
                log(LogLevel::Error, "event_bus", e.what());
            } catch (...) {
                log(LogLevel::Error, "event_bus", "subscriber threw a non-standard exception");
            }
        }
    }
}
void EventBus::remove_owner(const std::string& owner) {
    // 检查整个嵌套回调栈，并在修改订阅状态前拒绝等待自身。
    for (auto* frame = callback_frame; frame; frame = frame->previous)
        if (frame->owner == owner)
            throw std::logic_error("cannot remove an active event callback owner on its own thread");
    std::vector<std::shared_ptr<Slot>> removed;
    {
        std::lock_guard lock(state_->mutex);
        for (auto& [id, entries] : state_->slots) {
            std::erase_if(entries, [&](auto& weak) {
                auto slot = weak.lock();
                if (!slot)
                    return true;
                if (slot->identity.owner != owner)
                    return false;
                {
                    std::lock_guard execution_lock(slot->execution_mutex);
                    slot->active.store(false);
                }
                removed.push_back(std::move(slot));
                return true;
            });
        }
    }
    for (const auto& slot : removed) {
        std::unique_lock lock(slot->execution_mutex);
        slot->quiescent.wait(lock, [&] {
            return slot->in_flight == 0;
        });
    }
}
}
