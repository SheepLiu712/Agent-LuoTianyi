#pragma once
#include <agentluo/contracts/audio.hpp>
#include <agentluo/contracts/system.hpp>
#include <agentluo/kernel/event_bus.hpp>
#include <stdexcept>
#include <utility>

namespace agentluo::audio::detail {
class AudioCallbacks {
    EventBus& events_;
    inline static thread_local const AudioCallbacks* active_{};

  public:
    const ResourceIdentity identity = current_resource_identity();
    explicit AudioCallbacks(EventBus& events) : events_(events) {
    }
    class Scope {
        const AudioCallbacks* previous_;

      public:
        explicit Scope(const AudioCallbacks& owner) : previous_(std::exchange(active_, &owner)) {
        }
        ~Scope() {
            active_ = previous_;
        }
    };
    void require_control_thread() const {
        if (active_ == this)
            throw std::logic_error("schedule audio controls outside audio callbacks/events");
    }
    template <class Event> void publish(Event event) const {
        ResourceScope resource(identity);
        Scope scope(*this);
        events_.publish(std::move(event));
    }
};
}
