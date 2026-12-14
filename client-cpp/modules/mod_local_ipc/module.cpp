#include <agentluo/support/module_config.hpp>
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/system.hpp>
#include <cstddef>
#include <string>
#include <vector>
#include "client.hpp"
#include "unix_listener.hpp"
#include <atomic>
#include <cerrno>
#include <memory>
#include <poll.h>
#include <sys/socket.h>
#include <filesystem>
#include <thread>
#include <unistd.h>

namespace agentluo::local_ipc_detail {
constexpr std::size_t kMaxClients = 16;
constexpr int kPollTimeoutMs = 20;
class LocalIpc final : public IModule {
    ModuleContext* context_{};
    ResourceIdentity identity_;
    std::shared_ptr<std::atomic<bool>> alive_ = std::make_shared<std::atomic<bool>>(false);
    std::string path_;
    UnixListener listener_;
    std::thread worker_;
    std::unique_ptr<RpcDispatcher> dispatcher_;
    std::shared_ptr<PendingBytes> pending_bytes_ = std::make_shared<PendingBytes>();
    void run() {
        ResourceScope scope(identity_);
        std::vector<Client> clients;
        while (*alive_) {
            std::vector<pollfd> polls{{listener_.fd(), POLLIN, 0}};
            for (const auto& client : clients)
                polls.push_back({client.socket_fd_,
                                 static_cast<short>((!client.closing_ && client.output_.empty() &&
                                                             client.pending_.size() < kMaxPendingRequests
                                                         ? POLLIN
                                                         : 0) |
                                                    (client.output_.empty() ? 0 : POLLOUT)),
                                 0});
            const int count = ::poll(polls.data(), polls.size(), kPollTimeoutMs);
            if (count < 0) {
                if (errno == EINTR)
                    continue;
                break;
            }
            // 仅推进 poll 前已有的客户端，随后再接受新连接。
            for (std::size_t i = clients.size(); i > 0; --i) {
                if (!*alive_)
                    break;
                if (!progress_client(clients[i - 1], polls[i].revents, *dispatcher_, pending_bytes_)) {
                    ::close(clients[i - 1].socket_fd_);
                    clients.erase(clients.begin() + static_cast<std::ptrdiff_t>(i - 1));
                }
            }
            if (polls[0].revents & POLLIN)
                accept_clients(clients);
        }
        for (auto& client : clients) {
            // Stop never waits for owner work. Best-effort ordered failures precede socket closure.
            for (auto& pending : client.pending_) {
                pending.result_ = rejected("IPC_STOPPED", "local IPC stopped before the request executed");
                pending.lease_.reset();
            }
            try {
                complete_client_requests(client);
                if (!client.output_.empty())
                    send_client_output(client);
            } catch (const std::exception&) {
            }
            ::close(client.socket_fd_);
        }
    }

    void accept_clients(std::vector<Client>& clients) {
        for (std::size_t accepted = 0; accepted < kMaxClients && *alive_; ++accepted) {
            const int socket_fd = ::accept4(listener_.fd(), nullptr, nullptr, SOCK_NONBLOCK | SOCK_CLOEXEC);
            if (socket_fd < 0)
                break;
            if (clients.size() >= kMaxClients)
                ::close(socket_fd);
            else
                clients.push_back(Client{socket_fd, {}, {}, {}});
        }
    }

    void cleanup() noexcept {
        listener_.close();
    }

  public:
    ~LocalIpc() override {
        stop();
    }

    ModuleManifest manifest() const override {
        ModuleManifest manifest{"local_ipc"};
        manifest.needs_main_thread_tick = true;
        manifest.provides_services = {{ILocalIpcService::kServiceId, 1}};
        manifest.service_dependencies = {{IKernelControlService::kServiceId, 1, false}};
        return manifest;
    }

    void init(ModuleContext& context) override {
        context_ = &context;
        identity_ = current_resource_identity();
        dispatcher_ = std::make_unique<RpcDispatcher>(context, alive_);
        const auto config = module_config(context);
        if (config.contains("socket_path"))
            path_ = config.at("socket_path").get<std::string>();
        else if (!context.paths().socket_path.empty())
            path_ = context.paths().socket_path;
        else if (!context.paths().runtime_dir.empty())
            path_ = (std::filesystem::path(context.paths().runtime_dir) / "agentluo.sock").string();
        else
            path_ = "/tmp/agentluo-cpp.sock";
        listener_.bind(path_, static_cast<int>(kMaxClients));
    }

    void start() override {
        *alive_ = true;
        context_->services().register_service<ILocalIpcService>(std::make_shared<ILocalIpcService>());
        worker_ = std::thread([this] {
            run();
        });
    }

    void stop() override {
        *alive_ = false;
        if (worker_.joinable())
            worker_.join();
        if (context_)
            context_->services().unregister_service<ILocalIpcService>();
        cleanup();
    }

    void shutdown() override {
        cleanup();
        context_ = nullptr;
    }
};
} // namespace agentluo::local_ipc_detail
#if AGENTLUO_DYNAMIC_MODULES
AGENTLUO_EXPORT_CONTRACT_MODULE(agentluo::local_ipc_detail::LocalIpc)
#else
extern "C" agentluo::IModule* agentluo_create_local_ipc() {
    return new agentluo::local_ipc_detail::LocalIpc;
}
#endif
