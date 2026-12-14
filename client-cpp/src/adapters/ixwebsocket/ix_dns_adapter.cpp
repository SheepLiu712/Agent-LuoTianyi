#include "ix_dns_adapter.hpp"
#include <agentluo/kernel/pinned_task_executor.hpp>
#include <utility>

namespace agentluo::ix_detail {
bool start_dns_worker(std::function<void()> task) {
    return start_pinned_task(std::move(task));
}
}
