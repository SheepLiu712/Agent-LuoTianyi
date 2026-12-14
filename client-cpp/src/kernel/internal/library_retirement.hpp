#pragma once
#include <memory>

namespace agentluo::detail {
void retain_library(const std::shared_ptr<void>& handle);
void collect_libraries() noexcept;
}
