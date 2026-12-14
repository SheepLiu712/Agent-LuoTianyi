#pragma once
#include <string>
#include <vector>

namespace agentluo {
struct ModuleLifecycleEvent {
    static constexpr const char* kEventId = "agentluo.module_lifecycle.v1";
    std::string module_id, state, detail;
};

struct ModuleDegradedEvent {
    static constexpr const char* kEventId = "agentluo.module.degraded.v1";
    std::string module_id;
    std::vector<std::string> missing_optional_services;
    std::string detail;
};
}
