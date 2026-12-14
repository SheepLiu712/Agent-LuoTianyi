#pragma once

#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <string>
#include <utility>
#include "redaction.hpp"
#include <agentluo/support/atomic_file.hpp>
#include <deque>
#include <mutex>

namespace agentluo::diagnostics_detail {
constexpr std::size_t kMaxLogFieldBytes = 2048;
constexpr std::size_t kMaxLogRows = 256;
constexpr std::size_t kMaxLogRingBytes = 256 * 1024;

class RedactedLogRing {
    std::mutex mutex_;
    std::deque<std::string> rows_;
    std::size_t retained_bytes_{};

    static std::string clean_field(std::string text, std::size_t limit) {
        // 超大输入整体隐藏，不能先截取原文而把截断边界内的凭据泄漏出去。
        if (text.size() > kMaxLogRedactionInputBytes)
            return "[REDACTED: oversized log field]";
        text = redact_log_sensitive(std::move(text));
        if (text.size() > limit) {
            auto end = limit;
            while (end && (static_cast<unsigned char>(text[end]) & 0xc0) == 0x80)
                --end;
            text.resize(end);
        }
        // 复制为紧凑字符串，截断后的 capacity 不能继续占有整条原始消息。
        return std::string(text.data(), text.size());
    }

  public:
    void record(std::string level, std::string module, std::string message) {
        std::lock_guard lock(mutex_);
        // 串行清洗，避免多生产者同时持有脱敏和转义临时副本。
        agentluo::Json row = {{"level", clean_field(std::move(level), 32)},
                              {"module", clean_field(std::move(module), 128)},
                              {"message", clean_field(std::move(message), kMaxLogFieldBytes)}};
        auto line = row.dump(-1, ' ', false, agentluo::Json::error_handler_t::replace);
        line.push_back('\n');
        const auto line_bytes = line.capacity() + sizeof(std::string) + 64;
        while (!rows_.empty() && (rows_.size() >= kMaxLogRows || line_bytes > kMaxLogRingBytes - retained_bytes_)) {
            retained_bytes_ -= rows_.front().capacity() + sizeof(std::string) + 64;
            rows_.pop_front();
        }
        rows_.push_back(std::move(line));
        retained_bytes_ += line_bytes;
    }

    void export_to(const std::string& path) {
        std::deque<std::string> snapshot;
        {
            std::lock_guard lock(mutex_);
            snapshot = rows_;
        }
        agentluo::AtomicFile output(path);
        for (const auto& line : snapshot)
            output.write(line);
        output.commit();
    }
};
} // namespace agentluo::diagnostics_detail
