/**
 * 内建插件的非阻塞动作适配器，保留有限数量的 future 并消费完成结果。
 */
#pragma once
#include <agentluo/contracts/json.hpp>
#include <string>
#include <utility>
#include <agentluo/kernel/logger.hpp>
#include <algorithm>
#include <chrono>
#include <functional>
#include <future>
#include <mutex>
#include <vector>

namespace agentluo::ui_shell {
class UiActionBridge {
    struct Result {
        std::string action;
        std::future<Json> future;
    };
    std::function<std::future<Json>(const std::string&, const Json&)> submit_;
    std::function<void(const std::string&, const std::string&)> reject_;
    std::mutex mutex_;
    std::vector<Result> results_;

    void collect_locked() {
        std::erase_if(results_, [](auto& result) {
            if (result.future.wait_for(std::chrono::milliseconds(0)) != std::future_status::ready)
                return false;
            try {
                (void)result.future.get();
            } catch (const std::exception&) {
                // 失败详情走 GUI 状态，日志只记录有界动作名，避免输出凭据或正文。
                log(LogLevel::Warning, "ui_shell", "built-in action failed: " + result.action);
            }
            return true;
        });
    }

  public:
    UiActionBridge(decltype(submit_) submit, decltype(reject_) reject)
        : submit_(std::move(submit)), reject_(std::move(reject)) {
        results_.reserve(64);
    }
    void collect() {
        std::lock_guard lock(mutex_);
        collect_locked();
    }
    void submit(const std::string& action, const Json& payload) {
        std::lock_guard lock(mutex_);
        collect_locked();
        if (results_.size() >= 64) {
            reject_(action, "debug bridge result queue full");
            log(LogLevel::Warning, "ui_shell", "built-in action rejected: result queue full");
            return;
        }
        try {
            results_.push_back({action.substr(0, 256), submit_(action, payload)});
        } catch (const std::exception& error) {
            reject_(action, error.what());
            log(LogLevel::Warning, "ui_shell", "built-in action submission failed");
        }
        collect_locked();
    }
};
} // 命名空间 agentluo::ui_shell
