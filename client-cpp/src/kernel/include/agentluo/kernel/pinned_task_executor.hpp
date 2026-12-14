#pragma once
#include <functional>

namespace agentluo {
// Bounded background work. The current resource identity pins the callable
// through thread exit and capture destruction. Dynamic builds require a pin.
bool start_pinned_task(std::function<void()> task);
}
