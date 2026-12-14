#pragma once
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <optional>
#include <stdexcept>
#include <string>
#include <utility>
#include "rpc_dispatcher.hpp"
#include <algorithm>
#include <chrono>
#include <exception>
#include <memory>
#include <string_view>
#include <cerrno>
#include <deque>
#include <poll.h>
#include <sys/socket.h>

namespace agentluo::local_ipc_detail {
constexpr std::size_t kMaxInputBytes = 128 * 1024;
constexpr std::size_t kMaxOutputBytes = 128 * 1024;
constexpr std::size_t kMaxPendingRequests = 4;
constexpr std::size_t kReceiveBufferBytes = 4096;
constexpr std::size_t kErrorReserveBytes = 2048;
struct Pending {
    Json id_;
    std::shared_ptr<PendingLease> lease_;
    AwaitResult result_;
    std::chrono::steady_clock::time_point deadline_ = std::chrono::steady_clock::now() + kRpcResultLifetime;
};
struct Client {
    int socket_fd_;
    std::string input_, output_;
    std::deque<Pending> pending_;
    std::shared_ptr<PendingBytes> bytes_ = std::make_shared<PendingBytes>();
    bool closing_{};
    std::chrono::steady_clock::time_point progress_deadline_ = std::chrono::steady_clock::now() + kRpcResultLifetime;
};

inline void output(Client& client, Json value) {
    if (client.output_.size() >= kMaxOutputBytes)
        throw std::length_error("IPC output byte limit");
    auto wire =
        rpc_wire(value, std::min(kMaxRpcResultBytes + kErrorReserveBytes, kMaxOutputBytes - client.output_.size() - 1));
    client.output_ += wire;
    client.output_ += '\n';
}

inline void line(Client& client,
          const std::string& text,
          RpcDispatcher& dispatcher,
          const std::shared_ptr<PendingBytes>& process_bytes) {
    Json id = nullptr;
    std::shared_ptr<PendingLease> lease;
    try {
        auto request = parse_rpc(text);
        if (request.is_object() && request.contains("id")) {
            if (!valid_rpc_id(request.at("id")))
                throw RpcError("INVALID_REQUEST", "id must be a scalar or a string of at most 128 bytes");
            id = request.at("id");
        }
        const auto request_bytes = rpc_json_bytes(request, kConnectionPendingBytes);
        // 预留返回值、ID、任务节点和请求临时副本，不把条目数当作内存额度。
        const auto charge = 2 * kMaxRpcResultBytes + kErrorReserveBytes + 2 * request_bytes;
        lease = std::make_shared<PendingLease>(process_bytes, client.bytes_, charge);
        auto result = dispatcher.dispatch(request, lease);
        client.pending_.push_back({std::move(id), std::move(lease), std::move(result)});
        return;
    } catch (const RpcError& error) {
        client.pending_.push_back(
            {id, {}, rejected(error.code_.substr(0, 64), std::string(std::string_view(error.what()).substr(0, 256)))});
    } catch (const Json::parse_error&) {
        client.pending_.push_back({id, {}, rejected("PARSE_ERROR", "invalid JSON request")});
    } catch (const Json::exception&) {
        client.pending_.push_back({id, {}, rejected("INVALID_PARAMS", "invalid request parameters")});
    } catch (const std::length_error&) {
        client.pending_.push_back({id, {}, rejected("CAPACITY_EXCEEDED", "IPC pending byte or structure limit")});
    } catch (const std::exception&) {
        client.pending_.push_back({id, {}, rejected("REQUEST_FAILED", "IPC request failed")});
    }
}

inline bool receive_client(Client& client) {
    char buffer[kReceiveBufferBytes];
    const auto available = kMaxInputBytes - client.input_.size();
    if (!available) {
        client.pending_.push_back({nullptr, {}, rejected("CAPACITY_EXCEEDED", "IPC input line limit exceeded")});
        std::string{}.swap(client.input_);
        client.closing_ = true;
        return true;
    }
    const auto received_bytes = ::recv(client.socket_fd_, buffer, std::min(sizeof(buffer), available), 0);
    if (received_bytes > 0) {
        client.input_.append(buffer, static_cast<std::size_t>(received_bytes));
        client.progress_deadline_ = std::chrono::steady_clock::now() + kRpcResultLifetime;
        if (client.input_.size() == kMaxInputBytes && client.input_.find('\n') == std::string::npos) {
            client.pending_.push_back({nullptr, {}, rejected("CAPACITY_EXCEEDED", "IPC input line limit exceeded")});
            std::string{}.swap(client.input_);
            client.closing_ = true;
        }
    } else if (received_bytes == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR))
        return false;
    return true;
}

inline void queue_client_requests(Client& client,
                           RpcDispatcher& dispatcher,
                           const std::shared_ptr<PendingBytes>& process_bytes) {
    while (!client.closing_ && client.pending_.size() < kMaxPendingRequests) {
        const auto newline = client.input_.find('\n');
        if (newline == std::string::npos)
            break;
        auto text = client.input_.substr(0, newline);
        client.input_.erase(0, newline + 1);
        line(client, text, dispatcher, process_bytes);
    }
}

inline void complete_client_requests(Client& client) {
    for (auto& pending : client.pending_) {
        if (std::chrono::steady_clock::now() >= pending.deadline_) {
            // 即使慢读端阻塞队首输出，也不能无限保留后续 future 和服务句柄。
            pending.result_ = rejected("REQUEST_TIMEOUT", "IPC result retention deadline exceeded");
            pending.lease_.reset();
        }
    }
    // 为下一条完整响应和固定错误保留空间，慢读端通过背压停止继续收请求。
    while (!client.pending_.empty() &&
           client.output_.size() <= kMaxOutputBytes - kMaxRpcResultBytes - kErrorReserveBytes) {
        auto& pending = client.pending_.front();
        std::optional<Json> value;
        try {
            if (std::chrono::steady_clock::now() >= pending.deadline_)
                throw RpcError("REQUEST_TIMEOUT", "IPC result retention deadline exceeded");
            value = pending.result_();
            if (value)
                output(client, success(pending.id_, std::move(*value)));
        } catch (const RpcError& error) {
            output(client,
                   failure(pending.id_, error.code_, std::string(std::string_view(error.what()).substr(0, 256))));
            value = Json{};
        } catch (const std::length_error&) {
            output(client, failure(pending.id_, "RESPONSE_TOO_LARGE", "IPC response limit exceeded"));
            value = Json{};
        } catch (const std::exception&) {
            output(client, failure(pending.id_, "REQUEST_FAILED", "IPC request failed"));
            value = Json{};
        }
        if (!value)
            break;
        client.pending_.pop_front();
    }
}

inline bool send_client_output(Client& client) {
    const auto sent_bytes = ::send(client.socket_fd_, client.output_.data(), client.output_.size(), MSG_NOSIGNAL);
    if (sent_bytes > 0) {
        client.output_.erase(0, static_cast<std::size_t>(sent_bytes));
        client.progress_deadline_ = std::chrono::steady_clock::now() + kRpcResultLifetime;
    } else if (sent_bytes < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)
        return false;
    return true;
}

inline bool progress_client(Client& client,
                     short flags,
                     RpcDispatcher& dispatcher,
                     const std::shared_ptr<PendingBytes>& process_bytes) {
    bool closed = (flags & (POLLERR | POLLNVAL)) != 0;
    if ((!client.input_.empty() || !client.output_.empty() || client.closing_) &&
        std::chrono::steady_clock::now() >= client.progress_deadline_)
        return false;
    try {
        if ((flags & POLLIN) && !client.closing_)
            closed |= !receive_client(client);
        if (!closed) {
            queue_client_requests(client, dispatcher, process_bytes);
            complete_client_requests(client);
        }
        if (!client.output_.empty())
            closed |= !send_client_output(client);
        if ((flags & POLLHUP) || (client.closing_ && client.output_.empty() && client.pending_.empty()))
            closed = true;
    } catch (const std::exception&) {
        closed = true;
    }
    return !closed;
}
} // namespace agentluo::local_ipc_detail
