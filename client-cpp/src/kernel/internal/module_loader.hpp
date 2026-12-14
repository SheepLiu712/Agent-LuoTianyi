#pragma once
#include "module_lifecycle.hpp"
#include "owner_queue.hpp"

namespace agentluo::detail {
struct ModuleLoader {
    ModuleLifecycle& lifecycle;
    OwnerQueue& queue;
    RuntimePaths paths;
    ModuleManager::AbiValidator validator;
    std::map<std::string, std::pair<ModuleManager::Factory, ModuleManager::Destroy>> factories;

    std::unique_ptr<LoadedModule> prepare(const ModuleSpec& spec);
};
}
