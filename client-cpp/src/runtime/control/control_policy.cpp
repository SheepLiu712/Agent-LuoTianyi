#include "control_state.hpp"
#include <algorithm>

namespace agentluo::runtime::control {
bool valid_id(const std::string& id) {
    return !id.empty() && id.size() <= Policy::kMaxIdBytes &&
        id.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_") == std::string::npos;
}
Code authorize(const State& state, const Request& request) {
    switch (request.action) {
    case Action::List:
    case Action::Load:
    case Action::Unload:
    case Action::Reload:
    case Action::SwapProvider:
    case Action::UnloadUi:
        break;
    default:
        return Code::InvalidRequest;
    }
    if (request.observed && request.subject != "ui_shell" && request.subject != "debug_panel")
        return Code::Denied;
    const auto subject = state.policy.capabilities.find(request.subject);
    if (subject == state.policy.capabilities.end() || !subject->second.contains(request.action))
        return Code::Denied;
    if (request.action == Action::UnloadUi && request.subject != "ui_shell" && request.subject != "debug_panel")
        return Code::Denied;
    if (request.subject == "diagnostics" &&
        (request.action == Action::Reload || request.action == Action::SwapProvider ||
         request.module.config || request.module.path))
        return Code::Denied;
    if (request.action == Action::List || request.action == Action::UnloadUi)
        return Code::Ok;
    if (!valid_id(request.module.id) || (request.action == Action::SwapProvider && !valid_id(request.old_id)))
        return Code::InvalidRequest;
    const auto protected_id = [&](const std::string& id) {
        return id == "kernel" || id == "host" || id == "ui_shell" || id == request.subject;
    };
    if (request.action != Action::Load &&
        (protected_id(request.module.id) || (request.action == Action::SwapProvider && protected_id(request.old_id))))
        return Code::Denied;
    return Code::Ok;
}
bool beneath(const std::filesystem::path& path, const std::filesystem::path& root) {
    auto part = path.begin();
    for (const auto& root_part : root) {
        if (part == path.end() || *part++ != root_part)
            return false;
    }
    return part != path.end();
}
std::filesystem::path canonical_path(const std::string& text) {
    if (text.empty() || text.size() > Policy::kMaxPathBytes || text.find('\0') != std::string::npos ||
        text.find_first_of("\r\n") != std::string::npos)
        throw Code::InvalidPath;
    const std::filesystem::path path(text);
    for (const auto& part : path)
        if (part == "..")
            throw Code::InvalidPath;
    std::error_code error;
    auto resolved = std::filesystem::weakly_canonical(std::filesystem::absolute(path), error);
    if (error)
        throw Code::InvalidPath;
    return resolved;
}
std::string resolve_path(const State& state, const Request& request, const std::string& configured) {
    const auto chosen = request.module.path && !request.module.path->empty() ? *request.module.path : configured;
    const auto fallback = (state.module_root / ("libmod_" + request.module.id + ".so")).string();
    const auto resolved = canonical_path(chosen.empty() ? fallback : chosen);
    const auto lexical = std::filesystem::absolute(chosen.empty() ? fallback : chosen).lexically_normal();
    if (beneath(lexical, state.module_root) && !beneath(resolved, state.module_root))
        throw Code::InvalidPath;
    // A configured candidate is trusted host policy, including custom paths outside the module directory.
    if (!configured.empty() && resolved == canonical_path(configured))
        return resolved.string();
    if (beneath(resolved, state.module_root))
        return chosen.empty() ? std::string{} : resolved.string();
    for (const auto& root : state.policy.additional_module_roots)
        if (beneath(resolved, root))
            return resolved.string();
    throw Code::InvalidPath;
}

Code check_impact(ModuleManager& manager, const std::vector<ModuleInfo>& modules,
                  const Request& request, bool& handed_off) {
    if (request.action == Action::Load && modules.size() >= Policy::kMaxModules &&
        std::none_of(modules.begin(), modules.end(), [&](const auto& info) {
            return info.manifest.id == request.module.id;
        }))
        return Code::LimitExceeded;
    if (request.action != Action::Load && request.action != Action::UnloadUi) {
        for (const auto& info : modules)
            if ((info.manifest.id == request.module.id || info.manifest.id == request.old_id) && render_host(info))
                return Code::Denied;
        if (request.action == Action::Reload || request.action == Action::SwapProvider) {
            const auto& target = request.action == Action::SwapProvider ? request.old_id : request.module.id;
            const auto affected = manager.preview_impact(target);
            for (const auto& info : modules) {
                const auto& id = info.manifest.id;
                if (std::find(affected.begin(), affected.end(), id) == affected.end())
                    continue;
                if (render_host(info) || id == "kernel" || id == "host" || (id == request.subject && !request.observed))
                    return Code::Denied;
                if (id == request.subject)
                    handed_off = true;
            }
        }
    }
    handed_off = handed_off || (request.observed && request.action == Action::UnloadUi);
    return Code::Ok;
}
} // namespace agentluo::runtime::control

namespace agentluo::runtime {
KernelControlPolicy KernelControlPolicy::production() {
    using Action = KernelControlAction;
    return {{{"debug_panel", {Action::List, Action::Load, Action::Unload, Action::Reload,
                            Action::SwapProvider, Action::UnloadUi}},
             {"ui_shell", {Action::List, Action::Load, Action::Unload, Action::Reload,
                            Action::SwapProvider, Action::UnloadUi}},
             {"diagnostics", {Action::List, Action::Load, Action::Unload}},
             {"local_ipc", {Action::List, Action::Load, Action::Unload, Action::Reload, Action::SwapProvider}}}, {}};
}
}
