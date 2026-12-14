#include "module_snapshot.hpp"
#include <stdexcept>

namespace agentluo::detail {
namespace {
class MetadataBudget {
  public:
    explicit MetadataBudget(std::size_t bytes) : remaining_(bytes) {}
    void charge(std::size_t count, std::size_t bytes = 1) {
        if (bytes != 0 && count > remaining_ / bytes)
            throw std::length_error("module metadata budget exceeded");
        remaining_ -= count * bytes;
    }
    void text(const std::string& value) {
        charge(value.size());
        charge(1); // Retained string terminator; object storage is charged by its container.
    }
    void strings(const std::vector<std::string>& values) {
        charge(values.size(), sizeof(std::string));
        for (const auto& value : values)
            text(value);
    }
    void manifest(const ModuleManifest& value) {
        text(value.id);
        text(value.version);
        strings(value.requires_mods);
        strings(value.optional_mods);
        charge(value.provides_services.size(), sizeof(ServiceDescriptor));
        for (const auto& service : value.provides_services)
            text(service.service_id);
        charge(value.service_dependencies.size(), sizeof(ServiceDependency));
        for (const auto& dependency : value.service_dependencies)
            text(dependency.service_id);
    }
  private:
    std::size_t remaining_;
};
}
std::vector<ModuleInfo> snapshot(const ModuleGraph& graph) {
    std::vector<ModuleInfo> result;
    result.reserve(graph.order.size());
    for (const auto& id : graph.order) {
        const auto& e = *graph.loaded.at(id);
        result.push_back({e.manifest, e.degraded.empty() ? "started" : "degraded", e.path, e.degraded, e.detail});
    }
    return result;
}
std::vector<ModuleInfo> snapshot(const ModuleGraph& graph, std::size_t max_count, std::size_t max_bytes) {
    if (graph.loaded.size() > max_count || graph.order.size() > max_count)
        throw std::length_error("module metadata count exceeded");
    MetadataBudget budget(max_bytes);
    budget.charge(sizeof(std::vector<ModuleInfo>));
    budget.charge(graph.order.size(), sizeof(ModuleInfo));
    // Complete preflight over references only: no ModuleInfo/manifest is copied until this succeeds.
    for (const auto& id : graph.order) {
        const auto& entry = *graph.loaded.at(id);
        budget.manifest(entry.manifest);
        budget.charge(sizeof("degraded")); // Upper bound for the retained state text, including its terminator.
        budget.text(entry.path);
        budget.strings(entry.degraded);
        budget.text(entry.detail);
    }
    return snapshot(graph);
}
}
