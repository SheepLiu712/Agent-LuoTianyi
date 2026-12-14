/**
 * 依赖标准库文件系统和环境变量接口，提供宿主私有的路径查找与规范化工具。
 */
#pragma once
#include <cstdlib>
#include <filesystem>
#include <optional>
#include <string>
#include <vector>
#ifndef AGENTLUO_INSTALL_PROFILE_DIR
#define AGENTLUO_INSTALL_PROFILE_DIR "/usr/local/share/agentluo/profiles"
#endif
namespace agentluo::runtime::detail {
inline std::filesystem::path executable_directory(const char* argument) {
#if defined(__linux__)
    std::error_code error;
    const auto executable = std::filesystem::read_symlink("/proc/self/exe", error);
    if (!error)
        return executable.parent_path();
#endif
    return std::filesystem::absolute(argument).parent_path();
}
inline std::filesystem::path first_existing(const std::vector<std::filesystem::path>& candidates, bool directory) {
    for (const auto& candidate : candidates) {
        std::error_code error;
        if (directory ? std::filesystem::is_directory(candidate, error)
                      : std::filesystem::is_regular_file(candidate, error))
            return candidate.lexically_normal();
    }
    return candidates.front().lexically_normal();
}
inline std::filesystem::path installed_profile(const std::filesystem::path& base, const std::filesystem::path& name) {
    return first_existing({base / "config" / "profiles" / name,
                           base.parent_path() / "share" / "agentluo" / "profiles" / name,
                           std::filesystem::path(AGENTLUO_INSTALL_PROFILE_DIR) / name},
                          false);
}
inline std::optional<std::string> env(const char* name) {
    const char* value = std::getenv(name);
    if (!value || !*value)
        return {};
    return std::string(value);
}
inline std::filesystem::path absolute_from(const std::filesystem::path& base, const std::string& value) {
    auto path = std::filesystem::path(value);
    if (path.is_relative())
        path = base / path;
    return path.lexically_normal();
}
inline std::filesystem::path profile_argument(const std::filesystem::path& base,
                                              const std::string& value,
                                              const std::optional<std::string>& config_dir) {
    const auto raw = std::filesystem::path(value);
    if (raw.is_absolute() || raw.has_parent_path())
        return std::filesystem::absolute(raw).lexically_normal();
    const auto filename = raw.has_extension() ? raw : std::filesystem::path(value + ".json");
    if (config_dir)
        return absolute_from(base, (std::filesystem::path(*config_dir) / filename).string());
    return installed_profile(base, filename);
}
}
