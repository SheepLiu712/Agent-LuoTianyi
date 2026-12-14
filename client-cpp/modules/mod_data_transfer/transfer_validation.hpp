#pragma once
#include <agentluo/contracts/data_transfer.hpp>
#include <agentluo/support/byte_budget.hpp>
#include <agentluo/support/http_client.hpp>

namespace agentluo::data_transfer_detail {
// 导出仅写盘；导入接口按值持有输入，不能照搬导出的磁盘额度。
constexpr std::size_t kMaximumExportBytes = 512 * 1024 * 1024;
constexpr std::size_t kMaximumImportBytes = 4 * 1024 * 1024;
constexpr std::size_t kMaximumRetainedImportBytes = 8 * 1024 * 1024;
constexpr std::size_t kPathBytes = 4096;
constexpr std::size_t kIdentifierBytes = 1024;

inline void check_field(const std::string& value, std::size_t length, std::size_t capacity) {
    if (value.size() > length || value.capacity() > capacity)
        throw http::CapacityError("data transfer parameter byte limit exceeded");
}

inline void check_path(const std::string& path) {
    check_field(path, kPathBytes, 2 * kPathBytes);
    if (path.empty() || path.find('\0') != std::string::npos)
        throw std::invalid_argument("invalid output path");
}

inline void check_identifier(const std::string& id) {
    check_field(id, kIdentifierBytes, 2 * kIdentifierBytes);
    if (id.empty())
        throw std::invalid_argument("data transfer ID is required");
}

inline void check_scope(const std::string& scope) {
    check_field(scope, 16, 32);
    if (scope != "all" && scope != "chat" && scope != "memory")
        throw std::invalid_argument("scope must be all, chat or memory");
}

inline void check_export_format(const std::string& format) {
    check_field(format, 32, 64);
    if (format != "zip" && format != "markdown" && format != "txt")
        throw std::invalid_argument("format must be zip, markdown or txt");
}

inline void check_import_format(const std::string& format) {
    check_field(format, 32, 64);
    if (format != "auto" && format != "native" && format != "chatgpt" && format != "sillytavern" && format != "generic")
        throw std::invalid_argument("source_format must be auto, native, chatgpt, sillytavern or generic");
}

inline void check_commit(const std::string& id, const std::string& mode, bool confirm) {
    check_identifier(id);
    check_field(mode, 16, 32);
    if (mode != "merge" && mode != "replace")
        throw std::invalid_argument("mode must be merge or replace");
    if (mode == "replace" && !confirm)
        throw std::invalid_argument("replace requires confirm_replace=true");
}

inline std::size_t preview_bytes(const std::string& format, const std::string& scope,
                                 const std::string& character, const std::vector<std::byte>& bytes) {
    if (bytes.capacity() > kMaximumImportBytes)
        throw http::CapacityError("import payload allocation exceeds 4 MiB limit");
    check_import_format(format);
    check_scope(scope);
    check_field(character, 256, 1024);
    if (bytes.empty())
        throw std::invalid_argument("import payload is empty");
    return bytes.capacity() + format.capacity() + scope.capacity() + character.capacity() + 1024;
}

inline ByteLease reserve_import(const ByteBudget& budget, std::size_t bytes) {
    try {
        return budget.acquire(bytes);
    } catch (const std::length_error&) {
        throw http::CapacityError("import queued and active payloads exceed 8 MiB limit");
    }
}
} // namespace agentluo::data_transfer_detail
