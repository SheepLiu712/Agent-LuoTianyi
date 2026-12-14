#include "module_transaction.hpp"
#include <agentluo/kernel/logger.hpp>
#include <algorithm>
#include <stdexcept>

namespace agentluo::detail {
std::optional<ModuleSpec> ModuleTransaction::configuration(const std::string& id) const {
    if (auto it = graph.loaded.find(id); it != graph.loaded.end())
        return it->second->spec();
    if (auto it = configurations.find(id); it != configurations.end())
        return it->second;
    return std::nullopt;
}
void ModuleTransaction::apply_defaults(ModuleSpec& spec) const {
    if (const auto saved = configuration(spec.id)) {
        if (spec.path.empty())
            spec.path = saved->path;
        if (spec.config.payload.empty())
            spec.config = saved->config;
    }
}
ModuleResult ModuleTransaction::load(std::span<const ModuleSpec> specs) {
    ModuleGraph::Modules pending;
    std::vector<std::string> activating;
    std::string failure;
    try {
        auto candidates = configurations;
        for (const auto& spec : specs) {
            const auto& id = spec.id;
            candidates[id] = spec;
            if (!spec.enabled)
                continue;
            if (graph.loaded.contains(id) || pending.contains(id))
                throw std::runtime_error("duplicate module: " + id);
            if (graph.resolve_module_alias(id) != id)
                throw std::runtime_error("module ID is bound to a replacement provider: " + id);
            auto& entry = pending[id];
            entry = loader.prepare(spec);
        }
        std::map<std::string, LoadedModule*> all;
        for (const auto& [id, entry] : graph.loaded)
            all.emplace(id, entry.get());
        for (const auto& [id, entry] : pending)
            all.emplace(id, entry.get());
        auto sorted = graph.sort_modules(all);
        for (const auto& id : sorted) {
            if (!pending.contains(id))
                continue;
            activating.push_back(id);
            loader.lifecycle.activate(*pending.at(id));
        }
        graph.loaded.merge(pending);
        graph.order.swap(sorted);
        try {
            graph.refresh_degraded(loader.lifecycle.events);
        } catch (...) {
            graph.order.swap(sorted);
            for (const auto& id : activating)
                pending.insert(graph.loaded.extract(id));
            throw;
        }
        configurations.swap(candidates);
        return {};
    } catch (const std::exception& e) {
        failure = e.what();
    } catch (...) {
        failure = "non-standard exception while loading modules";
    }
    // Leave the DSO exception handler before destroying the failing module.
    for (auto it = activating.rbegin(); it != activating.rend(); ++it)
        loader.lifecycle.dispose(std::move(pending.at(*it)));
    for (auto& [id, entry] : pending)
        loader.lifecycle.dispose(std::move(entry));
    log(LogLevel::Error, "module_manager", failure);
    return {ModuleError::LoadFailed, std::move(failure)};
}
ModuleResult ModuleTransaction::unload(const std::string& id) {
    if (!graph.loaded.contains(id))
        return {ModuleError::NotLoaded, "module not loaded: " + id};
    for (const auto& [other, entry] : graph.loaded)
        if (other != id && graph.depends_on(*entry, *graph.loaded.at(id), true))
            return {ModuleError::DependencyRequired, "cannot unload " + id + ": required by " + other};
    graph.remove_aliases(id);
    std::erase(graph.order, id);
    auto node = graph.loaded.extract(id);
    loader.lifecycle.dispose(std::move(node.mapped()));
    graph.refresh_degraded(loader.lifecycle.events);
    return {};
}
ModuleResult ModuleTransaction::replace_module(const std::string& old_id, ModuleSpec replacement) {
    const auto& new_id = replacement.id;
    if (!graph.loaded.contains(old_id))
        return {ModuleError::NotLoaded, "module not loaded: " + old_id};
    if (!replacement.enabled || (new_id != old_id && graph.loaded.contains(new_id)))
        return {ModuleError::InvalidArgument, "invalid replacement module: " + new_id};
    apply_defaults(replacement);
    std::unique_ptr<LoadedModule> candidate;
    std::vector<ModuleSpec> before, after;
    auto previous_aliases = graph.aliases;
    std::optional<std::string> failure;
    try {
        const auto affected = graph.impact(old_id);
        candidate = loader.prepare(replacement);
        if (new_id != old_id) {
            const auto& provided = candidate->manifest.provides_services;
            if (graph.loaded.at(old_id)->manifest.provides_services.empty())
                throw std::runtime_error("target is not a service provider: " + old_id);
            for (const auto& service : graph.loaded.at(old_id)->manifest.provides_services) {
                if (std::none_of(provided.begin(), provided.end(), [&](const auto& s) {
                        return s.service_id == service.service_id && s.interface_version >= service.interface_version;
                    }))
                    throw std::runtime_error("replacement does not provide compatible service: " + service.service_id);
            }
            for (auto& [alias, target] : graph.aliases) {
                (void)alias;
                if (target == old_id)
                    target = new_id;
            }
            graph.aliases.erase(new_id);
            graph.aliases[old_id] = new_id;
        }
        std::map<std::string, LoadedModule*> proposed;
        for (const auto& [id, e] : graph.loaded)
            if (id != old_id)
                proposed.emplace(id, e.get());
        proposed.emplace(new_id, candidate.get());
        (void)graph.sort_modules(proposed); // 停止任何模块前，先拒绝缺失的硬模块绑定/依赖环。
        for (const auto& id : affected) {
            before.push_back(graph.loaded.at(id)->spec());
            if (id != old_id)
                after.push_back(before.back());
        }
        after.push_back(std::move(replacement));
    } catch (const std::exception& e) {
        failure = e.what();
    } catch (...) {
        failure = "non-standard exception preparing replacement";
    }
    loader.lifecycle.dispose(std::move(candidate));
    if (failure) {
        graph.aliases.swap(previous_aliases);
        return {ModuleError::LoadFailed, std::move(*failure)};
    }
    for (auto it = before.rbegin(); it != before.rend(); ++it) {
        auto node = graph.loaded.extract(it->id);
        std::erase(graph.order, it->id);
        loader.lifecycle.dispose(std::move(node.mapped()));
    }
    auto result = load(after);
    if (result.ok())
        return result;
    graph.aliases.swap(previous_aliases);
    const auto restored = load(before);
    result.detail += restored.ok() ? "; previous modules restored" : "; rollback failed: " + restored.detail;
    log(LogLevel::Error, "module_manager", result.detail);
    return result;
}
}
