/**
 * 依赖资源身份与标准同步类型，声明带订阅者生命周期保护的类型化事件总线。
 */
#pragma once
#include <cstddef>
#include <agentluo/kernel/resource_scope.hpp>
#include <atomic>
#include <condition_variable>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

namespace agentluo {
template <class T> struct EventTraits {
    static const char* id() {
        return T::kEventId;
    }
};
class EventBus {
    struct Slot {
        // 销毁顺序至关重要：先销毁回调，再 dlclose。
        ResourceIdentity identity;
        std::function<void(std::shared_ptr<const void>)> callback;
        std::atomic<bool> active{true};
        std::mutex execution_mutex;
        std::condition_variable quiescent;
        std::size_t in_flight{0};
    };
    struct State {
        std::mutex mutex;
        std::unordered_map<std::string, std::vector<std::weak_ptr<Slot>>> slots;
    };

  public:
    class Subscription {
      public:
        Subscription() = default;
        Subscription(Subscription&& other) noexcept = default;
        Subscription& operator=(Subscription&& other) noexcept {
            if (this != &other) {
                reset();
                slot_ = std::move(other.slot_);
            }
            return *this;
        }
        Subscription(const Subscription&) = delete;
        Subscription& operator=(const Subscription&) = delete;
        ~Subscription() {
            reset();
        }
        void reset() noexcept {
            if (slot_) {
                slot_->active.store(false);
                slot_.reset();
            }
        }

      private:
        friend class EventBus;
        explicit Subscription(std::shared_ptr<Slot> slot) : slot_(std::move(slot)) {
        }
        std::shared_ptr<Slot> slot_;
    };
    EventBus();
    template <class T, class F> Subscription subscribe(F&& callback) {
        return subscribe_erased(EventTraits<T>::id(),
                                [fn = std::forward<F>(callback)](std::shared_ptr<const void> event) {
                                    fn(*std::static_pointer_cast<const T>(event));
                                });
    }
    template <class T> void publish(T event) {
        // 只要类型擦除后的载荷仍存在，就保持其删除器所在 DSO 已加载。
        struct Held {
            std::shared_ptr<void> library;
            T value;
        };
        auto held = std::make_shared<Held>(Held{current_resource_identity().library, std::move(event)});
        const T* value = &held->value;
        publish_erased(EventTraits<T>::id(), std::shared_ptr<const void>(held, value));
    }
    void remove_owner(const std::string& owner);

  private:
    Subscription subscribe_erased(const std::string& id, std::function<void(std::shared_ptr<const void>)> callback);
    void publish_erased(const std::string& id, std::shared_ptr<const void> event);
    std::shared_ptr<State> state_;
};
}
