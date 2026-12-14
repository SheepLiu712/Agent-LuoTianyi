/**
 * 依赖标准库路径和可选值类型，声明宿主命令行选项及配置文件选择入口。
 */
#pragma once
#include <filesystem>
#include <optional>
#include <string>
namespace agentluo::runtime {
struct RuntimeOptions {
    std::filesystem::path base;
    std::filesystem::path config_path;
    std::optional<std::string> cli_module_dir;
    std::optional<std::string> cli_data_dir;
    std::optional<std::string> cli_cache_dir;
    std::optional<std::string> cli_ca_file;
    std::optional<std::string> cli_runtime_dir;
    bool config_directory_from_cli{false};
    bool diagnose{false};
    bool list{false};
};
RuntimeOptions parse_options(int argc, char** argv);
}
