/**
 * 依赖 POSIX 文件操作，提供主目录解析、权限受限文件读取和原子持久化工具。
 */
#pragma once
// 无需加密/库依赖的 POSIX 持久化。新文件权限始终为 0600。
#include <agentluo/support/storage_utils.hpp>

namespace agentluo::private_file {
using storage::home;
using storage::read;
inline void write(const std::filesystem::path& path, std::string_view data) {
    AtomicFile output(path);
    output.write(data);
    output.commit(true);
}
}
