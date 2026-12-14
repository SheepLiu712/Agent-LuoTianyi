#pragma once
#include "loaded_module.hpp"
#include <map>

namespace agentluo::detail {
struct ModuleGraph {
    using Modules = std::map<std::string, std::unique_ptr<LoadedModule>>;
    Modules loaded;
    std::vector<std::string> order;
    std::map<std::string, std::string> aliases;

    std::vector<std::string> sort_modules(const std::map<std::string, LoadedModule*>& modules) const;
    std::string resolve_module_alias(const std::string& id) const;
    bool depends_on(const LoadedModule& consumer, const LoadedModule& provider, bool required_only) const;
    std::vector<std::string> impact(const std::string& id) const;
    void refresh_degraded(EventBus& events);
    void remove_aliases(const std::string& id);
};
}
