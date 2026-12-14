// Private build adapter. This header is neither installed nor part of the module ABI.
#pragma once
#include <functional>

namespace agentluo::ix_detail {
// Runs with the caller's ResourceIdentity. False means the bounded worker pool
// is full or a dynamic module identity is missing; cancellation never waits for
// a blocking system resolver to return.
bool start_dns_worker(std::function<void()> task);
}
