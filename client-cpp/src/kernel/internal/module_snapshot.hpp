#pragma once
#include "module_graph.hpp"

namespace agentluo::detail {
std::vector<ModuleInfo> snapshot(const ModuleGraph& graph);
std::vector<ModuleInfo> snapshot(const ModuleGraph& graph, std::size_t max_count, std::size_t max_bytes);
}
