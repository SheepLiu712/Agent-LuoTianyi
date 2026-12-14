#include "control_state.hpp"

namespace agentluo::runtime::control {
KernelControlResult result(Code code) {
    switch (code) {
    case Code::Ok: return {code, "completed", {}};
    case Code::Denied: return {code, "operation is not permitted", {}};
    case Code::InvalidRequest: return {code, "invalid module request", {}};
    case Code::InvalidPath: return {code, "module path is not permitted", {}};
    case Code::LimitExceeded: return {code, "control resource limit exceeded", {}};
    case Code::QueueFull: return {code, "owner queue is full", {}};
    case Code::Expired: return {code, "request deadline expired", {}};
    case Code::Cancelled: return {code, "owner queue request cancelled", {}};
    case Code::Stopped: return {code, "host control stopped", {}};
    case Code::NotLoaded: return {code, "module is not loaded", {}};
    case Code::DependencyRequired: return {code, "module has required consumers", {}};
    default: return {Code::OperationFailed, "module operation failed", {}};
    }
}
// Stack-local links preserve nested provider contexts without a per-thread registry.
// The resource scope encloses callbacks and the host's release of observer references.
class ObserverCallbackContext final {
  public:
    ObserverCallbackContext(State& state, const ResourceIdentity& identity)
        : resource_scope_(identity), state_(&state), previous_(active_) {
        active_ = this;
    }
    ~ObserverCallbackContext() { active_ = previous_; }
    ObserverCallbackContext(const ObserverCallbackContext&) = delete;
    ObserverCallbackContext& operator=(const ObserverCallbackContext&) = delete;
    static bool contains(const State* state) noexcept {
        for (auto* context = active_; context; context = context->previous_)
            if (context->state_ == state)
                return true;
        return false;
    }
  private:
    ResourceScope resource_scope_;
    const State* state_;
    ObserverCallbackContext* previous_;
    inline static thread_local ObserverCallbackContext* active_{};
};

bool in_observer_context(const State& state) {
    return ObserverCallbackContext::contains(&state);
}

bool notify_started(State& state, const Request& request, const std::shared_ptr<IKernelControlObserver>& observer) {
    if (!observer)
        return true;
    ObserverCallbackContext context(state, request.identity);
    try {
        return observer->started();
    } catch (...) {
        return false;
    }
}

void release_observer(State& state, const Request& request, std::shared_ptr<IKernelControlObserver>& observer) {
    ObserverCallbackContext context(state, request.identity);
    observer.reset();
}

void record(State& state, const Request& request, Code code) {
    if (state.audit.size() == Policy::kMaxAudit)
        state.audit.pop_front();
    state.audit.push_back({state.policy.capabilities.contains(request.subject) ? request.subject : "unknown",
                          request.action, valid_id(request.module.id) ? request.module.id : "invalid", code});
}
void finish(State& state, std::unique_lock<std::mutex>& lock, std::uint64_t id,
            KernelControlResult output) {
    auto node = state.pending.extract(id);
    if (node.empty())
        return;
    record(state, node.mapped().request, output.code);
    ++state.notifying;
    state.changed.notify_all();
    lock.unlock();
    {
        // The node's identity outlives both the observer callback and its destructor.
        ObserverCallbackContext context(state, node.mapped().request.identity);
        auto observer = std::move(node.mapped().observer);
        if (observer) {
            try {
                observer->completed(output);
            } catch (...) {
                std::lock_guard audit_lock(state.mutex);
                record(state, node.mapped().request, Code::OperationFailed);
            }
        }
        observer.reset();
        node.mapped().promise.set_value(std::move(output));
    }
    node = {};
    lock.lock();
    --state.notifying;
    state.changed.notify_all();
}
} // namespace agentluo::runtime::control
