#include "control_state.hpp"
#include <algorithm>
#include <stdexcept>

namespace agentluo::runtime::control {
bool caller_cancelled(const Request& request) {
    const auto& alive = request.module.options.request_alive;
    return alive && !alive->load();
}
void run_request(const std::weak_ptr<State>& weak, std::uint64_t id) {
    const auto state = weak.lock();
    if (!state)
        return;
    std::unique_lock lock(state->mutex);
    const auto found = state->pending.find(id);
    if (found == state->pending.end())
        return;
    auto rejection = state->alive ? authorize(*state, found->second.request) : Code::Stopped;
    if (current_resource_identity().owner != found->second.request.subject)
        rejection = Code::Denied;
    if (Clock::now() >= found->second.request.deadline)
        rejection = Code::Expired;
    // This is the final queued boundary. Once Running, caller cancellation cannot undo side effects.
    if ((rejection == Code::Ok || rejection == Code::Expired) && caller_cancelled(found->second.request))
        rejection = Code::Cancelled;
    if (rejection != Code::Ok) {
        finish(*state, lock, id, result(rejection));
        return;
    }
    const auto request = found->second.request;
    const auto stale_through = state->next_id;
    auto* manager = state->manager;
    found->second.phase = Pending::Phase::Running;
    ++state->executing;
    auto observer = found->second.observer;
    lock.unlock();
    auto output = result(Code::OperationFailed);
    bool handed_off = false;
    try {
        ResourceScope scope(request.identity);
        if (notify_started(*state, request, observer))
            output = execute(*state, request, *manager, handed_off);
        else
            output = result(Code::Denied);
    } catch (Code code) {
        output = result(code);
    } catch (const std::length_error&) {
        output = result(Code::LimitExceeded);
    } catch (...) {
        // Never pass through exception text or manager.last_error().
    }
    // Release the extra started reference before final notification, under the DSO identity.
    release_observer(*state, request, observer);
    lock.lock();
    if (handed_off && output.ok()) {
        while (true) {
            const auto stale = std::find_if(state->pending.begin(), state->pending.end(), [&](const auto& item) {
                return item.first != id && item.first <= stale_through &&
                    item.second.phase == Pending::Phase::Queued &&
                    item.second.request.subject == request.subject;
            });
            if (stale == state->pending.end())
                break;
            finish(*state, lock, stale->first, result(Code::Cancelled));
        }
    }
    finish(*state, lock, id, std::move(output));
    --state->executing;
    state->changed.notify_all();
}
struct QueueLease {
    std::weak_ptr<State> state;
    std::uint64_t id;
    ~QueueLease() {
        if (const auto held = state.lock()) {
            std::unique_lock lock(held->mutex);
            const auto found = held->pending.find(id);
            if (found != held->pending.end() && found->second.phase == Pending::Phase::Queued)
                finish(*held, lock, id, result(Code::Cancelled));
        }
    }
};

std::future<KernelControlResult> enqueue(const std::shared_ptr<State>& state, Request request,
                                         std::shared_ptr<IKernelControlObserver> observer) {
    const auto timeout = request.module.options.timeout;
    request.deadline = Clock::now() + std::clamp(timeout, std::chrono::milliseconds{1}, Policy::kMaxTimeout);
    std::unique_lock lock(state->mutex);
    auto code = state->alive ? authorize(*state, request) : Code::Stopped;
    if (code == Code::Ok && (timeout.count() < 1 || timeout > Policy::kMaxTimeout))
        code = Code::InvalidRequest;
    if (code == Code::Ok)
        code = validate_payload(request.module);
    if (code == Code::Ok && caller_cancelled(request))
        code = Code::Cancelled;
    if (code == Code::Ok && state->pending.size() >= Policy::kMaxPending)
        code = Code::QueueFull;
    std::promise<KernelControlResult> promise;
    auto future = promise.get_future();
    const auto id = ++state->next_id;
    state->pending.emplace(id, Pending{std::move(request), std::move(promise),
                                         Pending::Phase::Queued, std::move(observer)});
    if (code != Code::Ok) {
        finish(*state, lock, id, result(code));
        return future;
    }
    // Retain a local lease while posting, so a rejected post cannot destroy it under this mutex.
    auto lease = std::make_shared<QueueLease>();
    lease->state = state;
    lease->id = id;
    try {
        state->manager->post([weak = std::weak_ptr<State>(state), id, lease] { run_request(weak, id); });
    } catch (const std::length_error&) {
        finish(*state, lock, id, result(Code::QueueFull));
    } catch (...) {
        finish(*state, lock, id, result(Code::OperationFailed));
    }
    state->changed.notify_all();
    lock.unlock();
    return future;
}

void expire_requests(const std::shared_ptr<State>& state) {
    std::unique_lock lock(state->mutex);
    while (state->alive) {
        auto next = Clock::time_point::max();
        bool completed = false;
        for (const auto& [id, pending] : state->pending) {
            if (pending.phase != Pending::Phase::Queued)
                continue;
            const auto deadline = pending.request.deadline;
            if (deadline <= Clock::now()) {
                // Atomic tokens do not signal the condition variable; inspect them at the existing
                // deadline, without polling or extending retention. Owner execution checks them too.
                const auto code = caller_cancelled(pending.request) ? Code::Cancelled : Code::Expired;
                finish(*state, lock, id, result(code));
                completed = true;
                break; // Callbacks may reenter and change the map.
            }
            next = std::min(next, deadline);
        }
        if (completed)
            continue;
        if (next == Clock::time_point::max())
            state->changed.wait(lock);
        else
            state->changed.wait_until(lock, next);
    }
}
} // namespace agentluo::runtime::control
