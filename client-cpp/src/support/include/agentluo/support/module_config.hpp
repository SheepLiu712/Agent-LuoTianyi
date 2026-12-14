/**
 * 依赖模块上下文与 JSON，合并显式模块配置和宿主运行路径默认值。
 */
#pragma once
#include <agentluo/contracts/json.hpp>
#include <stdexcept>
#include <string>
#include <agentluo/kernel/module.hpp>
namespace agentluo {
inline Json module_config(const ModuleContext& context) {
    const auto payload = context.config();
    return payload.empty() ? Json::object() : Json::parse(payload);
}

// An empty override asks the manager to reuse the saved configuration.
inline ModuleConfig encode_module_config(const Json& config) {
    return {config.empty() ? std::string{} : config.dump()};
}

inline std::vector<ModuleSpec> parse_module_specs(const Json& config_json) {
    if (!config_json.is_object())
        throw std::invalid_argument("profile must be an object");
    const auto& modules = config_json.at("modules");
    if (!modules.is_array())
        throw std::invalid_argument("modules must be an array");
    std::vector<ModuleSpec> specs;
    specs.reserve(modules.size());
    for (const auto& item : modules) {
        ModuleSpec spec;
        if (!item.is_object())
            throw std::invalid_argument("module entry must be an object");
        item.at("id").get_to(spec.id);
        spec.path = item.value("path", "");
        spec.enabled = item.value("enabled", true);
        if (item.contains("config"))
            spec.config = encode_module_config(item.at("config"));
        specs.push_back(std::move(spec));
    }
    return specs;
}

// 显式模块配置优先于宿主路径。宿主路径为空时保留
// 原有独立运行默认值（包括嵌入 ModuleManager 的测试）。
inline Json runtime_config(const ModuleContext& context) {
    auto config = module_config(context);
    auto fallback = [&](const char* key, const std::string& value) {
        if (!config.contains(key) && !value.empty())
            config[key] = value;
    };
    fallback("config_dir", context.paths().config_dir);
    fallback("data_dir", context.paths().data_dir);
    fallback("cache_dir", context.paths().cache_dir);
    fallback("runtime_dir", context.paths().runtime_dir);
    fallback("ca_file", context.paths().ca_file);
    if (!context.paths().server_url_override.empty())
        config["server_url"] = context.paths().server_url_override;
    return config;
}
}
