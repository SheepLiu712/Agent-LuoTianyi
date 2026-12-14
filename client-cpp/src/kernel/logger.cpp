/**
 * 依赖标准时间、格式化流和互斥锁，按统一 UTC 格式串行输出模块日志。
 */
#include <string>
#include <agentluo/kernel/logger.hpp>
#include <chrono>
#include <ctime>
#include <iomanip>
#include <iostream>
#include <mutex>
namespace agentluo {
void log(LogLevel level, std::string_view module, std::string_view message) {
    static std::mutex mutex;
    std::lock_guard lock(mutex);
    const auto now = std::chrono::system_clock::now();
    const auto time = std::chrono::system_clock::to_time_t(now);
    std::tm utc{};
#ifdef _WIN32
    gmtime_s(&utc, &time);
#else
    gmtime_r(&time, &utc);
#endif
    const auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(now.time_since_epoch()).count() % 1000;
    constexpr const char* names[] = {"DEBUG", "INFO", "WARN", "ERROR"};
    std::clog << std::put_time(&utc, "%Y-%m-%dT%H:%M:%S") << '.' << std::setfill('0') << std::setw(3) << ms << "Z ["
              << names[static_cast<int>(level)] << "] [" << module << "] " << message << '\n';
}
}
