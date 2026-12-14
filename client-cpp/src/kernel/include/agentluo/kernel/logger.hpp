/**
 * 依赖标准字符串视图，声明内核统一日志级别与写入入口。
 */
#pragma once
#include <string>
#include <string_view>
namespace agentluo {
enum class LogLevel {
    Debug,
    Info,
    Warning,
    Error
};
void log(LogLevel level, std::string_view module, std::string_view message);
}
