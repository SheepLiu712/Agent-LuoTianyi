/**
 * 依赖内核运行路径、JSON 与宿主路径工具，加载 profile 并保留路径优先级和模块配置注入规则。
 */
#include <optional>
#include <string>
#include "profile.hpp"
#include <agentluo/support/module_config.hpp>
#include "paths.hpp"
#include <fstream>
#include <stdexcept>
#include <utility>
#ifndef AGENTLUO_INSTALL_LIBDIR
#define AGENTLUO_INSTALL_LIBDIR "lib"
#endif
#ifndef AGENTLUO_INSTALL_MODULE_DIR
#define AGENTLUO_INSTALL_MODULE_DIR "/usr/local/lib/agentluo/modules"
#endif
namespace agentluo::runtime {
namespace {
using detail::absolute_from;
using detail::env;
using detail::first_existing;
bool provided(const std::optional<std::string>& value) {
    return value && !value->empty();
}
struct ProfileView {
    const nlohmann::json& json_paths;
    const nlohmann::json& configured_modules;
    std::optional<std::string> json_path(const char* key) const {
        if (json_paths.contains(key)) {
            const auto value = json_paths.at(key).get<std::string>();
            if (!value.empty())
                return value;
        }
        return {};
    }
    std::optional<std::string> module_config_value(const std::string& id, const char* key) const {
        for (const auto& item : configured_modules)
            if (item.is_object() && item.value("id", std::string{}) == id) {
                const auto cfg = item.value("config", nlohmann::json::object());
                if (cfg.is_object() && cfg.contains(key)) {
                    const auto value = cfg.at(key).get<std::string>();
                    if (!value.empty())
                        return value;
                }
            }
        return {};
    }
};
RuntimePaths resolve_paths(const RuntimeOptions& options, const ProfileView& profile) {
    const auto& base = options.base;
    const auto& config_path = options.config_path;
    const auto home = env("HOME").value_or(env("USERPROFILE").value_or(std::string{}));
    const auto choose_path = [&](const std::optional<std::string>& cli,
                                 const char* env_name,
                                 const std::optional<std::string>& json,
                                 std::string fallback) {
        if (provided(cli))
            return absolute_from(base, *cli).string();
        if (auto value = env(env_name))
            return absolute_from(base, *value).string();
        if (json)
            return absolute_from(base, *json).string();
        if (!fallback.empty())
            return absolute_from(base, fallback).string();
        return std::string{};
    };
    const auto default_home_path = [&](const char* suffix) {
        return home.empty() ? std::string{} : (std::filesystem::path(home) / suffix).string();
    };
    auto data_json = profile.json_path("data_dir");
    if (!data_json)
        data_json = profile.module_config_value("auth", "data_dir");
    if (!data_json)
        data_json = profile.module_config_value("local_ux", "data_dir");
    auto cache_json = profile.json_path("cache_dir");
    if (!cache_json)
        cache_json = profile.module_config_value("sync_sqlite", "cache_dir");
    agentluo::RuntimePaths paths;
    const std::optional<std::string> cli_config_directory =
        options.config_directory_from_cli ? std::optional<std::string>(config_path.parent_path().string())
                                          : std::nullopt;
    paths.config_dir = choose_path(cli_config_directory,
                                   "AGENTLUO_CONFIG_DIR",
                                   profile.json_path("config_dir"),
                                   config_path.parent_path().string());
    paths.data_dir = choose_path(
        options.cli_data_dir, "AGENTLUO_DATA_DIR", data_json, default_home_path(".local/share/agentluo-cpp"));
    paths.cache_dir =
        choose_path(options.cli_cache_dir, "AGENTLUO_CACHE_DIR", cache_json, default_home_path(".cache/agentluo-cpp"));
    paths.runtime_dir = choose_path(options.cli_runtime_dir,
                                    "AGENTLUO_RUNTIME_DIR",
                                    profile.json_path("runtime_dir"),
                                    default_home_path(".local/run/agentluo-cpp"));
    const auto default_modules = first_existing({base / "modules",
                                                 base.parent_path() / "lib" / "agentluo" / "modules",
                                                 base.parent_path() / AGENTLUO_INSTALL_LIBDIR / "agentluo" / "modules",
                                                 std::filesystem::path(AGENTLUO_INSTALL_MODULE_DIR)},
                                                true);
    paths.module_dir = choose_path(
        options.cli_module_dir, "AGENTLUO_MODULE_DIR", profile.json_path("module_dir"), default_modules.string());
    paths.socket_path = env("AGENTLUO_SOCKET_PATH").value_or(profile.json_path("socket_path").value_or(std::string{}));
    paths.ca_file = choose_path(options.cli_ca_file,
                                "AGENTLUO_CA_FILE",
                                profile.json_path("ca_file"),
                                profile.module_config_value("auth", "ca_file").value_or(std::string{}));
    paths.server_url_override =
        env("AGENTLUO_SERVER_URL")
            .value_or(profile.json_path("server_url_override")
                          .value_or(profile.module_config_value("auth", "server_url").value_or(std::string{})));
    if (!paths.socket_path.empty())
        paths.socket_path = absolute_from(base, paths.socket_path).string();
    if (paths.socket_path.empty()) {
        if (auto configured_socket = profile.module_config_value("local_ipc", "socket_path");
            configured_socket && !configured_socket->empty())
            paths.socket_path = absolute_from(base, *configured_socket).string();
        else if (!paths.runtime_dir.empty())
            paths.socket_path = (std::filesystem::path(paths.runtime_dir) / "agentluo.sock").string();
        else
            paths.socket_path = "/tmp/agentluo-cpp.sock";
    }
    return paths;
}
void inject_module_config(nlohmann::json& configured_modules,
                          const std::filesystem::path& base,
                          const std::filesystem::path& config_path,
                          const RuntimePaths& paths,
                          bool force_data,
                          bool force_cache,
                          bool force_ca) {
    for (auto& item : configured_modules) {
        if (!item.is_object())
            throw std::runtime_error("module entry must be an object");
        const auto id = item.value("id", std::string{});
        if (!item.contains("config"))
            item["config"] = nlohmann::json::object();
        if (!item["config"].is_object())
            throw std::runtime_error("module config must be an object: " + id);
        auto& module_config = item["config"];
        // 与公共运行配置的缺省规则一致；只有显式全局覆盖才替换模块自己的路径。
        const auto inject_path = [&](const char* key, const std::string& value, bool force = false) {
            if ((force || !module_config.contains(key)) && !value.empty())
                module_config[key] = value;
            else if (module_config.contains(key)) {
                const auto configured = module_config.at(key).get<std::string>();
                if (!configured.empty())
                    module_config[key] = absolute_from(base, configured).string();
            }
        };
        inject_path("data_dir", paths.data_dir, force_data);
        inject_path("cache_dir", paths.cache_dir, force_cache);
        inject_path("ca_file", paths.ca_file, force_ca);
        inject_path("config_dir", paths.config_dir);
        inject_path("runtime_dir", paths.runtime_dir);
        if (id == "auth")
            inject_path("credentials_path", {});
        if (id == "device_health")
            inject_path("disk_path", {});
        if (id == "diagnostics")
            module_config["profile_path"] = config_path.string();
        if (paths.server_url_override.size() && id == "auth")
            module_config["server_url"] = paths.server_url_override;
        if (id == "local_ipc") {
            if (!paths.socket_path.empty())
                module_config["socket_path"] = paths.socket_path;
        }
    }

}
}
RuntimeProfile load_profile(const RuntimeOptions& options) {
    const auto& config_path = options.config_path;
    std::ifstream input(config_path);
    if (!input)
        throw std::runtime_error("cannot open config: " + config_path.string());
    nlohmann::json config;
    input >> config;
    if (!config.is_object())
        throw std::runtime_error("profile must be an object");
    const auto json_paths =
        config.value("runtime_paths", nlohmann::json::object());
    if (!json_paths.is_object())
        throw std::runtime_error("runtime_paths must be an object");
    auto& configured_modules = config.at("modules");
    if (!configured_modules.is_array())
        throw std::runtime_error("modules must be an array");
    const ProfileView profile{json_paths, configured_modules};
    auto paths = resolve_paths(options, profile);
    bool force_data = provided(options.cli_data_dir) || env("AGENTLUO_DATA_DIR").has_value() ||
                      profile.json_path("data_dir").has_value();
    bool force_cache = provided(options.cli_cache_dir) || env("AGENTLUO_CACHE_DIR").has_value() ||
                       profile.json_path("cache_dir").has_value();
    bool force_ca = provided(options.cli_ca_file) || env("AGENTLUO_CA_FILE").has_value() ||
                    profile.json_path("ca_file").has_value();
    inject_module_config(configured_modules, options.base, config_path, paths, force_data, force_cache, force_ca);
    auto specs = parse_module_specs(config);
    return {std::move(config), std::move(paths), std::move(specs)};
}
}
