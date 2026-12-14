#pragma once
#include "module_graph.hpp"

namespace agentluo::detail {
struct ModuleLifecycle {
    EventBus& events;
    ServiceRegistry& services;
    void lifecycle(const LoadedModule&, const char* state) noexcept;
    void activate(LoadedModule&);
    void dispose(std::unique_ptr<LoadedModule>) noexcept;
    void clear(ModuleGraph&) noexcept;
};
}
