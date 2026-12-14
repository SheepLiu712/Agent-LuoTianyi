#include "control_state.hpp"
#include <agentluo/support/module_config.hpp>
#include <algorithm>

namespace agentluo::runtime::control {
KernelControlResult execute(State& state, const Request& request, ModuleManager& manager, bool& handed_off) {
    const auto modules = manager.list_modules(Policy::kMaxModules, Policy::kMaxMetadataBytes);
    if (request.action == Action::List)
        return metadata(modules);
    if (const auto code = check_impact(manager, modules, request, handed_off); code != Code::Ok)
        return result(code);
    ModuleResult operation;
    if (request.action == Action::Unload || request.action == Action::UnloadUi) {
        bool panel_removed = false;
        if (request.action == Action::UnloadUi) {
            const auto panel = std::find_if(modules.begin(), modules.end(), [](const auto& info) {
                return info.manifest.id == "debug_panel";
            });
            if (panel != modules.end()) {
                if (auto panel_result = manager.unload_module("debug_panel"); !panel_result)
                    return result(panel_result.code == ModuleError::DependencyRequired
                        ? Code::DependencyRequired : Code::OperationFailed);
                panel_removed = true;
            }
        }
        operation = manager.unload_module(request.module.id);
        if (!operation && panel_removed)
            return {Code::OperationFailed, "debug panel unloaded; UI shell remains loaded", {}};
    } else {
        const auto saved = manager.module_configuration(request.module.id);
        const auto configured_path = saved ? saved->path : std::string{};
        auto path = resolve_path(state, request, configured_path);
        auto config = request.module.config ? encode_module_config(*request.module.config) : ModuleConfig{};
        if (request.action == Action::Reload) {
            if (request.module.path && !request.module.path->empty() &&
                (configured_path.empty() || path != canonical_path(configured_path).string()))
                return result(Code::InvalidPath);
            operation = manager.reload_module(request.module.id, std::move(config));
        } else {
            ModuleSpec spec{request.module.id, std::move(path), std::move(config)};
            operation = request.action == Action::Load ? manager.load_module(std::move(spec))
                : manager.swap_service_provider(request.old_id, std::move(spec));
        }
    }
    switch (operation.code) {
    case ModuleError::None: return result(Code::Ok);
    case ModuleError::NotLoaded: return result(Code::NotLoaded);
    case ModuleError::DependencyRequired: return result(Code::DependencyRequired);
    default: return result(Code::OperationFailed);
    }
}
} // namespace agentluo::runtime::control
