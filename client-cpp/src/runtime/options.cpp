/**
 * 依赖宿主私有路径工具和标准库，解析既有 CLI 并按环境与安装布局选择配置文件。
 */
#include <optional>
#include <string>
#include "options.hpp"
#include "paths.hpp"
#include <stdexcept>
#include <utility>
#ifndef AGENTLUO_DEFAULT_PROFILE
#define AGENTLUO_DEFAULT_PROFILE "config/profiles/tspi3m-dev.json"
#endif
namespace agentluo::runtime {
using detail::absolute_from;
using detail::env;
using detail::first_existing;
using detail::installed_profile;
using detail::profile_argument;
RuntimeOptions parse_options(int argc, char** argv) {
    RuntimeOptions options;
    const auto base = detail::executable_directory(argv[0]);
    options.base = base;
    const auto env_config_dir = env("AGENTLUO_CONFIG_DIR");
    std::filesystem::path config_path =
        env_config_dir
            ? absolute_from(
                  base,
                  (std::filesystem::path(*env_config_dir) / std::filesystem::path(AGENTLUO_DEFAULT_PROFILE).filename())
                      .string())
            : first_existing({base / AGENTLUO_DEFAULT_PROFILE,
                              installed_profile(base, std::filesystem::path(AGENTLUO_DEFAULT_PROFILE).filename())},
                             false);
    std::optional<std::filesystem::path> cli_config;
    std::optional<std::string> cli_profile;
    for (int i = 1; i < argc; ++i) {
        const std::string arg = argv[i];
        auto value = [&](const char* option) -> std::string {
            if (i + 1 >= argc)
                throw std::invalid_argument(std::string("missing value for ") + option);
            return argv[++i];
        };
        if (arg == "--config")
            cli_config = std::filesystem::path(value("--config"));
        else if (arg == "--profile")
            cli_profile = value("--profile");
        else if (arg == "--module-dir")
            options.cli_module_dir = value("--module-dir");
        else if (arg == "--data-dir")
            options.cli_data_dir = value("--data-dir");
        else if (arg == "--cache-dir")
            options.cli_cache_dir = value("--cache-dir");
        else if (arg == "--ca-file")
            options.cli_ca_file = value("--ca-file");
        else if (arg == "--runtime-dir")
            options.cli_runtime_dir = value("--runtime-dir");
        else if (arg == "--diagnose")
            options.diagnose = true;
        else if (arg == "--list-and-exit")
            options.list = true;
        else
            throw std::invalid_argument("unknown argument: " + arg);
    }
    if (auto env_profile = env("AGENTLUO_PROFILE"))
        config_path = profile_argument(base, *env_profile, env_config_dir);
    if (cli_profile)
        config_path = profile_argument(base, *cli_profile, env_config_dir);
    if (cli_config)
        config_path = std::filesystem::absolute(*cli_config).lexically_normal();

    options.config_path = std::move(config_path);
    options.config_directory_from_cli = cli_config.has_value() || cli_profile.has_value();
    return options;
}
}
