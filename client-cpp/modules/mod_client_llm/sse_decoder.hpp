/**
 * 仅依赖标准库，提供模块私有 SSE 行与事件解码器，保留跨输入块的 CRLF 状态并限制缓冲容量。
 */
#pragma once

#include <cstddef>
#include <functional>
#include <stdexcept>
#include <string>
#include <string_view>
#include <utility>

namespace agentluo::client_llm_detail {
class SseDecoder {
    static constexpr std::size_t kBufferLimitBytes = 1024 * 1024;
    std::function<void(std::string_view)> consume_;
    std::string line_;
    std::string event_;
    bool last_cr_{};

    void dispatch_event() {
        if (event_.empty())
            return;
        consume_(event_);
        event_.clear();
    }

    void consume_line() {
        if (line_.empty()) {
            dispatch_event();
        } else if (line_.starts_with("data:")) {
            auto value = std::string_view(line_).substr(5);
            if (value.starts_with(' '))
                value.remove_prefix(1);
            if (!event_.empty())
                event_ += '\n';
            event_ += value;
            if (event_.size() > kBufferLimitBytes)
                throw std::length_error("SSE event limit");
        }
        line_.clear();
    }

  public:
    explicit SseDecoder(std::function<void(std::string_view)> consume) : consume_(std::move(consume)) {
    }

    void feed(std::string_view bytes) {
        for (char character : bytes) {
            if (character == '\n' && last_cr_) {
                last_cr_ = false;
                continue;
            }
            last_cr_ = character == '\r';
            if (last_cr_ || character == '\n') {
                consume_line();
            } else {
                line_ += character;
                if (line_.size() > kBufferLimitBytes)
                    throw std::length_error("SSE line limit");
            }
        }
    }

    void finish() {
        if (!line_.empty())
            consume_line();
        dispatch_event();
    }
};
} // 命名空间 agentluo::client_llm_detail
