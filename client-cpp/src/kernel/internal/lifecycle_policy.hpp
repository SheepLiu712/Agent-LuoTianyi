#pragma once

#include <cstddef>
#include <agentluo/kernel/module_manager.hpp>

namespace agentluo::detail {
enum class LifecycleState {
    Prepared,
    Initializing,
    Initialized,
    Starting,
    Started,
    Stopping,
    Stopped,
    ShuttingDown,
    Shutdown,
    Retired
};

// Entering init/start creates cleanup obligations even if the call throws.
class LifecyclePolicy {
  public:
    LifecycleState state() const noexcept {
        return state_;
    }
    bool needs_stop() const noexcept {
        return state_ == LifecycleState::Starting || state_ == LifecycleState::Started;
    }
    bool needs_shutdown() const noexcept {
        return state_ == LifecycleState::Initializing || state_ == LifecycleState::Initialized ||
               needs_stop() || state_ == LifecycleState::Stopped;
    }
    bool advance(LifecycleState next) noexcept {
        if (!allows(next))
            return false;
        state_ = next;
        return true;
    }
    static ModuleError mutation_rejection(bool owner, bool mutating, bool callback) noexcept {
        if (!owner)
            return ModuleError::WrongThread;
        if (mutating)
            return ModuleError::ReentrantMutation;
        if (callback)
            return ModuleError::EventCallbackMutation;
        return ModuleError::None;
    }

  private:
    bool allows(LifecycleState next) const noexcept {
        using enum LifecycleState;
        switch (state_) {
        case Prepared:
            return next == Initializing || next == Retired;
        case Initializing:
            return next == Initialized || next == ShuttingDown;
        case Initialized:
            return next == Starting || next == ShuttingDown;
        case Starting:
            return next == Started || next == Stopping;
        case Started:
            return next == Stopping;
        case Stopping:
            return next == Stopped;
        case Stopped:
            return next == ShuttingDown;
        case ShuttingDown:
            return next == Shutdown;
        case Shutdown:
            return next == Retired;
        case Retired:
            return false;
        }
        return false;
    }
    LifecycleState state_{LifecycleState::Prepared};
};
}
