#pragma once
#include <chrono>

namespace dns_fixture {
enum class Event {
    resolver_entered,
    resolver_returned,
    exit_entered,
    tail_called,
    resolve_done,
    module_destroyed
};
void reset();
bool wait(Event event, std::chrono::milliseconds timeout = std::chrono::seconds(5));
bool seen(Event event);
void record(Event event);
void block_resolver(void (*tail)());
void release_resolver();
void release_exit();
void resolved(bool succeeded, bool cancelled);
bool succeeded();
bool was_cancelled();
}
