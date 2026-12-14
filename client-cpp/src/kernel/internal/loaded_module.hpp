#pragma once
#include "lifecycle_policy.hpp"
#include <memory>

namespace agentluo::detail {
struct LoadedModule {
    std::shared_ptr<std::atomic<bool>> alive = std::make_shared<std::atomic<bool>>(true);
    ResourceIdentity identity;
    ModuleManager::Destroy destroy;
    IModule* module{};
    ModuleManifest manifest;
    std::unique_ptr<ModuleContext> context;
    std::string path;
    std::vector<std::string> degraded;
    std::string detail;
    LifecyclePolicy lifecycle;

    ModuleSpec spec() const {
        return {manifest.id, path, {std::string(context->config())}};
    }
};
}
