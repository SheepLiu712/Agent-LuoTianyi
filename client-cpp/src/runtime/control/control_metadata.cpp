#include "control_state.hpp"
#include <agentluo/contracts/render_overlay.hpp>
#include <agentluo/support/json_budget.hpp>
#include <algorithm>

namespace agentluo::runtime::control {
Code validate_payload(const KernelModuleRequest& module) {
    const JsonBudget budget{.max_depth = 32, .node_bytes = 16, .charge_capacity = false};
    if (module.config && (!module.config->is_object() ||
        estimate_json_bytes(*module.config, Policy::kMaxRequestBytes, budget) > Policy::kMaxRequestBytes))
        return Code::LimitExceeded;
    if (module.path && (module.path->size() > Policy::kMaxPathBytes || module.path->find('\0') != std::string::npos))
        return Code::InvalidPath;
    return Code::Ok;
}

bool safe_token(const std::string& text) {
    return !text.empty() && text.size() <= Policy::kMaxIdBytes &&
        text.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.:-") == std::string::npos;
}
bool render_host(const ModuleInfo& info) {
    return std::any_of(info.manifest.provides_services.begin(), info.manifest.provides_services.end(),
                       [](const auto& item) { return item.service_id == IRenderOverlayHost::kServiceId; });
}
std::vector<std::string> clean_tokens(const std::vector<std::string>& values) {
    if (values.size() > Policy::kMaxMetadataItems)
        throw Code::LimitExceeded;
    std::vector<std::string> output;
    for (const auto& value : values)
        if (safe_token(value))
            output.push_back(value);
    return output;
}
KernelControlResult metadata(const std::vector<ModuleInfo>& modules) {
    if (modules.size() > Policy::kMaxModules)
        return result(Code::LimitExceeded);
    auto output = result(Code::Ok);
    for (const auto& info : modules) {
        if (!valid_id(info.manifest.id))
            continue;
        KernelModuleMetadata item;
        item.id = info.manifest.id;
        item.state = info.state == "started" || info.state == "degraded" ? info.state : "unavailable";
        if (info.path.size() <= Policy::kMaxPathBytes && info.path.find_first_of("\r\n\0", 0, 3) == std::string::npos)
            item.path = info.path;
        item.requires_mods = clean_tokens(info.manifest.requires_mods);
        item.optional_mods = clean_tokens(info.manifest.optional_mods);
        item.degraded = clean_tokens(info.degraded_dependencies);
        if (info.manifest.provides_services.size() > Policy::kMaxMetadataItems)
            throw Code::LimitExceeded;
        for (const auto& service : info.manifest.provides_services)
            if (safe_token(service.service_id))
                item.provides.push_back({service.service_id, service.interface_version});
        item.render_host = render_host(info);
        item.status_detail = info.status_detail.empty() ? "" : "dependencies unavailable";
        output.modules.push_back(std::move(item));
    }
    return output;
}
} // namespace agentluo::runtime::control
