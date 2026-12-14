/**
 * 依赖 POSIX 非阻塞套接字、poll 与私有 HTTP 路由，管理有界客户端、网络刷新和有序停机。
 */
#pragma once

#include <agentluo/contracts/system.hpp>
#include <cstddef>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#include "http.hpp"
#include "http_handler.hpp"
#include "network.hpp"
#include "state.hpp"
#include <agentluo/kernel/module.hpp>
#include <algorithm>
#include <arpa/inet.h>
#include <chrono>
#include <cstdint>
#include <memory>
#include <atomic>
#include <cerrno>
#include <cstring>
#include <functional>
#include <poll.h>
#include <sys/socket.h>
#include <thread>
#include <unistd.h>

namespace agentluo::pairing_detail {
using namespace std::chrono_literals;
inline constexpr std::size_t kMaxClients = 16;
inline constexpr std::size_t kReceiveBufferBytes = 2048;
inline constexpr int kPollTimeoutMs = 20;
inline constexpr auto kClientTimeoutSeconds = 5s;
inline constexpr auto kNetworkRefreshIntervalSeconds = 1s;
class PairingPollServer {
    using Clock = std::chrono::steady_clock;
    ModuleContext* context_{};
    ResourceIdentity identity_;
    std::shared_ptr<PairingState> state_;
    std::atomic<bool> running_{false};
    std::thread worker_;
    int listener_fd_{-1}, port_{};
    std::uint32_t bound_{};
    std::string requested_address_;

    struct Client {
        int socket_fd_;
        std::string input_, output_;
        Clock::time_point deadline_;
    };
    void close_listener() noexcept {
        if (listener_fd_ >= 0) {
            ::close(listener_fd_);
            listener_fd_ = -1;
        }
    }

    void update_network() {
        const auto address = PairingNetwork{}.advertised_address(bound_, requested_address_);
        state_->refresh_url(address.empty() ? "" : "http://" + address + ":" + std::to_string(port_) + "/pair");
    }

    bool progress(Client& client, short flags) {
        if (Clock::now() >= client.deadline_ || (flags & (POLLERR | POLLNVAL)))
            return false;
        if ((flags & POLLIN) && client.output_.empty()) {
            char buffer[kReceiveBufferBytes];
            const auto available = kMaxHeaderBytes + kMaxBodyBytes - client.input_.size();
            if (!available)
                return false;
            const auto transferred_bytes = ::recv(client.socket_fd_, buffer, std::min(sizeof(buffer), available), 0);
            if (transferred_bytes > 0)
                client.input_.append(buffer, static_cast<std::size_t>(transferred_bytes));
            else if (transferred_bytes == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR))
                return false;
            if (client.input_.size() > kMaxHeaderBytes + kMaxBodyBytes)
                return false;
            HttpRequest request;
            if (parse_http(client.input_, request)) {
                client.output_ = PairingHttpHandler(state_, port_, bound_).dispatch(request);
                std::string{}.swap(client.input_);
            }
        }
        if (!client.output_.empty()) {
            const auto transferred_bytes =
                ::send(client.socket_fd_, client.output_.data(), client.output_.size(), MSG_NOSIGNAL);
            if (transferred_bytes > 0) {
                client.output_.erase(0, static_cast<std::size_t>(transferred_bytes));
                if (client.output_.empty())
                    return false;
            } else if (transferred_bytes < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)
                return false;
        }
        return !(flags & POLLHUP);
    }

    void accept_clients(std::vector<Client>& clients) {
        // 每轮接收数量也有上限，避免连接洪泛饿死停机与现有客户端。
        for (std::size_t count = 0; count < kMaxClients && running_; ++count) {
            sockaddr_in peer{};
            socklen_t size = sizeof(peer);
            const int socket_fd =
                ::accept4(listener_fd_, reinterpret_cast<sockaddr*>(&peer), &size, SOCK_NONBLOCK | SOCK_CLOEXEC);
            if (socket_fd < 0)
                return;
            try {
                if (clients.size() < kMaxClients && PairingNetwork{}.accepts_peer(peer.sin_addr.s_addr)) {
                    clients.push_back({socket_fd, {}, {}, Clock::now() + kClientTimeoutSeconds});
                    continue;
                }
            } catch (...) {
                ::close(socket_fd);
                throw;
            }
            ::close(socket_fd);
        }
    }

    void run() noexcept {
        ResourceScope scope(identity_);
        std::vector<Client> clients;
        auto next_network_refresh = Clock::now() + kNetworkRefreshIntervalSeconds;
        try {
            while (running_) {
                if (Clock::now() >= next_network_refresh) {
                    update_network();
                    next_network_refresh = Clock::now() + kNetworkRefreshIntervalSeconds;
                }
                std::vector<pollfd> polls{{listener_fd_, POLLIN, 0}};
                for (const auto& client : clients)
                    polls.push_back(
                        {client.socket_fd_, static_cast<short>(client.output_.empty() ? POLLIN : POLLOUT), 0});
                if (::poll(polls.data(), polls.size(), kPollTimeoutMs) < 0) {
                    if (errno == EINTR)
                        continue;
                    throw std::runtime_error("pairing poll failed");
                }
                for (std::size_t i = clients.size(); i > 0; --i) {
                    bool keep = false;
                    try {
                        keep = progress(clients[i - 1], polls[i].revents);
                    } catch (const std::exception&) {
                    }
                    if (!keep) {
                        ::close(clients[i - 1].socket_fd_);
                        clients.erase(clients.begin() + static_cast<std::ptrdiff_t>(i - 1));
                    }
                }
                if (polls[0].revents & (POLLERR | POLLHUP | POLLNVAL))
                    throw std::runtime_error("pairing listener failed");
                if (polls[0].revents & POLLIN)
                    accept_clients(clients);
            }
        } catch (...) {
            running_ = false;
            state_->stop();
            try {
                context_->event_bus().publish(
                    SystemAlertEvent{"error", "PAIRING_LISTENER_STOPPED", "pairing listener stopped unexpectedly"});
            } catch (...) {
            }
        }
        for (const auto& client : clients)
            ::close(client.socket_fd_);
    }

  public:
    PairingPollServer(ModuleContext& context,
                      std::shared_ptr<PairingState> state,
                      int port,
                      std::uint32_t bound,
                      std::string requested_address)
        : context_(&context), identity_(current_resource_identity()), state_(std::move(state)), port_(port),
          bound_(bound), requested_address_(std::move(requested_address)) {
    }

    ~PairingPollServer() {
        stop();
    }

    int bound_port() const {
        return port_;
    }

    void start(const std::function<void()>& register_service) {
        sockaddr_in address{};
        address.sin_family = AF_INET;
        address.sin_addr.s_addr = bound_;
        address.sin_port = htons(static_cast<std::uint16_t>(port_));
        listener_fd_ = ::socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
        if (listener_fd_ < 0)
            throw std::runtime_error("pairing socket failed: " + std::string(std::strerror(errno)));
        try {
            int reuse = 1;
            if (::setsockopt(listener_fd_, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse)) < 0 ||
                ::bind(listener_fd_, reinterpret_cast<sockaddr*>(&address), sizeof(address)) < 0)
                throw std::runtime_error("pairing bind failed on port " + std::to_string(port_) + ": " +
                                         std::strerror(errno));
            if (::listen(listener_fd_, static_cast<int>(kMaxClients)) < 0)
                throw std::runtime_error("pairing listen failed");
            socklen_t length = sizeof(address);
            if (::getsockname(listener_fd_, reinterpret_cast<sockaddr*>(&address), &length) < 0)
                throw std::runtime_error("pairing getsockname failed");
            port_ = ntohs(address.sin_port);
            state_->start();
            update_network();
            register_service();
            running_ = true;
            worker_ = std::thread([this] {
                run();
            });
        } catch (...) {
            stop();
            throw;
        }
    }

    void stop() {
        running_ = false;
        if (state_)
            state_->stop();
        if (worker_.joinable())
            worker_.join();
        close_listener();
    }
};

} // namespace agentluo::pairing_detail
