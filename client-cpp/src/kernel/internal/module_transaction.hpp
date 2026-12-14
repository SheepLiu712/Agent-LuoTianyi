#pragma once
#include "module_loader.hpp"

namespace agentluo::detail {
struct ModuleTransaction {
    ModuleGraph& graph;
    ModuleLoader& loader;
    std::map<std::string, ModuleSpec> configurations;

    std::optional<ModuleSpec> configuration(const std::string& id) const;
    void apply_defaults(ModuleSpec& spec) const;
    ModuleResult load(std::span<const ModuleSpec> specs);
    ModuleResult unload(const std::string& id);
    ModuleResult replace_module(const std::string& old_id, ModuleSpec replacement);
};
}
