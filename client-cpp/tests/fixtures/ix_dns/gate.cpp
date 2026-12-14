// Kept in a host-linked DSO: these gates never pin the module being tested.
#include "gate.hpp"
#include <array>
#include <condition_variable>
#include <cstdlib>
#include <mutex>
#include <pthread.h>

namespace dns_fixture {
namespace {
std::mutex mutex;
std::condition_variable changed;
std::array<bool, 6> events{};
bool resolver_released{}, exit_released{}, success{}, cancelled{};
pthread_key_t exit_key;
pthread_once_t key_once = PTHREAD_ONCE_INIT;
struct Tail {
    void (*call)();
};

void thread_exit(void* value) {
    auto* tail = static_cast<Tail*>(value);
    {
        std::unique_lock lock(mutex);
        events[static_cast<int>(Event::exit_entered)] = true;
        changed.notify_all();
        changed.wait(lock, [] {
            return exit_released;
        });
    }
    tail->call(); // executes module code after the kernel worker set finished
    delete tail;
}
void make_key() {
    if (pthread_key_create(&exit_key, thread_exit) != 0)
        std::abort();
}
}
void reset() {
    std::lock_guard lock(mutex);
    events.fill(false);
    resolver_released = exit_released = success = cancelled = false;
}
bool wait(Event event, std::chrono::milliseconds timeout) {
    std::unique_lock lock(mutex);
    return changed.wait_for(lock, timeout, [&] {
        return events[static_cast<int>(event)];
    });
}
bool seen(Event event) {
    std::lock_guard lock(mutex);
    return events[static_cast<int>(event)];
}
void record(Event event) {
    std::lock_guard lock(mutex);
    events[static_cast<int>(event)] = true;
    changed.notify_all();
}
void block_resolver(void (*callback)()) {
    // pthread key destructors deliberately avoid __cxa_thread_atexit_impl:
    // a C++ thread_local destructor in the test module would let glibc pin it
    // automatically, masking the exact missing ResourceIdentity under test.
    if (pthread_once(&key_once, make_key) != 0)
        std::abort();
    auto* tail = new Tail{callback};
    if (pthread_setspecific(exit_key, tail) != 0)
        std::abort();
    std::unique_lock lock(mutex);
    events[static_cast<int>(Event::resolver_entered)] = true;
    changed.notify_all();
    changed.wait(lock, [] {
        return resolver_released;
    });
    events[static_cast<int>(Event::resolver_returned)] = true;
    changed.notify_all();
}
void release_resolver() {
    std::lock_guard lock(mutex);
    resolver_released = true;
    changed.notify_all();
}
void release_exit() {
    std::lock_guard lock(mutex);
    exit_released = true;
    changed.notify_all();
}
void resolved(bool succeeded, bool value) {
    std::lock_guard lock(mutex);
    success = succeeded;
    cancelled = value;
    events[static_cast<int>(Event::resolve_done)] = true;
    changed.notify_all();
}
bool succeeded() {
    std::lock_guard lock(mutex);
    return success;
}
bool was_cancelled() {
    std::lock_guard lock(mutex);
    return cancelled;
}
}
