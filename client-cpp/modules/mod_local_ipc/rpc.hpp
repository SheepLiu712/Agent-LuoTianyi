#pragma once
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <functional>
#include <future>
#include <stdexcept>
#include <string>
#include <utility>
#include "wire_limits.hpp"
#include <atomic>
#include <chrono>
#include <memory>
#include <optional>

namespace agentluo::local_ipc_detail {
using namespace std::chrono_literals;
constexpr auto kRpcResultLifetime = 15s;
constexpr std::size_t kConnectionPendingBytes = 640 * 1024;
constexpr std::size_t kProcessPendingBytes = 1024 * 1024;
struct PendingBytes {
    std::atomic<std::size_t> used_{};
};
struct PendingLease {
    std::shared_ptr<PendingBytes> process_, connection_;
    std::size_t bytes_;
    PendingLease(const PendingLease&) = delete;
    PendingLease& operator=(const PendingLease&) = delete;
    PendingLease(std::shared_ptr<PendingBytes> process, std::shared_ptr<PendingBytes> connection, std::size_t bytes)
        : process_(std::move(process)), connection_(std::move(connection)), bytes_(bytes) {
        if (bytes > kConnectionPendingBytes - connection_->used_.load() ||
            bytes > kProcessPendingBytes - process_->used_.load())
            throw std::length_error("IPC pending byte limit");
        process_->used_ += bytes;
        connection_->used_ += bytes;
    }
    ~PendingLease() {
        process_->used_ -= bytes_;
        connection_->used_ -= bytes_;
    }
};
struct RpcError : std::runtime_error {
    std::string code_;
    RpcError(std::string code, std::string message) : std::runtime_error(std::move(message)), code_(std::move(code)) {
    }
};
inline Json failure(const Json& id, const std::string& code, const std::string& message) {
    return {{"id", id}, {"ok", false}, {"error", {{"code", code}, {"message", message}}}};
}
inline Json success(const Json& id, Json result) {
    if (rpc_json_bytes(result, kMaxRpcResultBytes) > kMaxRpcResultBytes)
        throw RpcError("RESPONSE_TOO_LARGE", "IPC result structure limit exceeded");
    Json response = {{"id", id}, {"ok", true}};
    response["result"] = std::move(result);
    return response;
}
using AwaitResult = std::function<std::optional<Json>()>;
template <class T, class Convert>
AwaitResult
await(std::future<T> future, std::shared_ptr<void> service, Convert convert, std::shared_ptr<PendingLease> lease = {}) {
    // 保持目标 DSO 存活，直到 future 与转换闭包均已销毁。
    struct HeldResult {
        std::shared_ptr<void> service_;
        std::shared_ptr<PendingLease> lease_;
        std::future<T> future_;
        Convert convert_;
        std::chrono::steady_clock::time_point deadline_;
    };
    auto held = std::make_shared<HeldResult>(HeldResult{std::move(service),
                                                        std::move(lease),
                                                        std::move(future),
                                                        std::move(convert),
                                                        std::chrono::steady_clock::now() + kRpcResultLifetime});
    return [held]() -> std::optional<Json> {
        if (std::chrono::steady_clock::now() >= held->deadline_)
            throw RpcError("REQUEST_TIMEOUT", "IPC result retention deadline exceeded");
        if (held->future_.wait_for(0ms) != std::future_status::ready)
            return {};
        auto value = held->convert_(held->future_.get());
        if (rpc_json_bytes(value, kMaxRpcResultBytes) > kMaxRpcResultBytes)
            throw RpcError("RESPONSE_TOO_LARGE", "IPC result structure limit exceeded");
        return value;
    };
}
inline AwaitResult immediate(Json value) {
    return [value = std::move(value)]() mutable {
        return std::optional<Json>(std::move(value));
    };
}
inline AwaitResult rejected(std::string code, std::string message) {
    return [code = std::move(code), message = std::move(message)]() -> std::optional<Json> {
        throw RpcError(code, message);
    };
}
} // namespace agentluo::local_ipc_detail
