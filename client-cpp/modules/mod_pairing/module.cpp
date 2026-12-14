/**
 * 依赖内核模块接口与私有 poll 服务，读取配对配置、注册服务并协调生命周期。
 */
#include <agentluo/support/module_config.hpp>
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/pairing.hpp>
#include <agentluo/contracts/json.hpp>
#include <stdexcept>
#include <string>
#include <agentluo/kernel/module.hpp>
#include <arpa/inet.h>
#include <cstdint>
#include <memory>
#include "network.hpp"
#include "poll_server.hpp"
#include "service.hpp"
#include "state.hpp"

namespace agentluo::pairing_detail {
int config_number(const Json& config, const char* name, int fallback, int minimum, int maximum) {
    const int value = config.value(name, fallback);
    if (value < minimum || value > maximum)
        throw std::invalid_argument(std::string("invalid pairing ") + name);
    return value;
}

class PairingModule final : public IModule {
    ModuleContext* context_{};
    std::shared_ptr<PairingState> state_;
    std::unique_ptr<PairingPollServer> server_;
    int port_{};
    std::uint32_t bound_{};
    std::string requested_address_;
    bool registered_{};

  public:
    ~PairingModule() override {
        stop();
    }

    ModuleManifest manifest() const override {
        ModuleManifest manifest{"pairing"};
        manifest.provides_services = {{IPairingService::kServiceId, 1}};
        return manifest;
    }

    void init(ModuleContext& context) override {
        context_ = &context;
        const auto config = module_config(context);
        port_ = config_number(config, "port", 8721, 0, 65535);
        const auto bind = config.value("bind_address", std::string("0.0.0.0"));
        in_addr address{};
        if (::inet_pton(AF_INET, bind.c_str(), &address) != 1 ||
            (address.s_addr && !is_loopback_address(address.s_addr) && !is_private_address(address.s_addr)))
            throw std::invalid_argument("pairing bind_address must be IPv4 LAN, loopback or 0.0.0.0");
        bound_ = address.s_addr;
        requested_address_ = config.value("advertise_address", std::string{});
        if (!requested_address_.empty()) {
            in_addr advertised_address{};
            if (::inet_pton(AF_INET, requested_address_.c_str(), &advertised_address) != 1 ||
                (!is_private_address(advertised_address.s_addr) &&
                 !(is_loopback_address(bound_) && is_loopback_address(advertised_address.s_addr))))
                throw std::invalid_argument("pairing advertise_address must be a LAN IPv4 address");
        }
        state_ = std::make_shared<PairingState>(config_number(config, "code_ttl_seconds", 300, 1, 3600),
                                                config_number(config, "session_ttl_seconds", 86400, 1, 604800));
    }

    void start() override {
        try {
            server_ = std::make_unique<PairingPollServer>(*context_, state_, port_, bound_, requested_address_);
            server_->start([this] {
                port_ = server_->bound_port();
                context_->services().register_service<IPairingService>(std::make_shared<PairingService>(state_));
                registered_ = true;
            });
        } catch (...) {
            if (server_)
                port_ = server_->bound_port();
            stop();
            throw;
        }
    }

    void stop() override {
        if (server_)
            server_->stop();
        if (state_)
            state_->stop();
        if (context_ && registered_)
            context_->services().unregister_service<IPairingService>();
        registered_ = false;
        server_.reset();
    }

    void shutdown() override {
        stop();
        state_.reset();
        context_ = nullptr;
    }
};
} // namespace agentluo::pairing_detail
using agentluo::pairing_detail::PairingModule;
#if AGENTLUO_DYNAMIC_MODULES
AGENTLUO_EXPORT_CONTRACT_MODULE(PairingModule)
#else
extern "C" agentluo::IModule* agentluo_create_pairing() {
    return new PairingModule;
}
#endif
