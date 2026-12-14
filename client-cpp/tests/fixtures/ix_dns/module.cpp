#include <agentluo/support/module_config.hpp>
#include <agentluo/contracts/abi.hpp>
#include "gate.hpp"
#include <agentluo/kernel/module.hpp>
#include <agentluo/kernel/resource_scope.hpp>
#include <atomic>
#include <ixwebsocket/IXDNSLookup.h>
#include <ixwebsocket/IXWebSocket.h>
#include <memory>
#include <netdb.h>
#include <string>
#include <thread>

namespace {
void thread_tail() {
    dns_fixture::record(dns_fixture::Event::tail_called);
}

class Module final : public agentluo::IModule {
    std::atomic<bool> cancelled_{false};
    bool websocket_mode_{};
    std::thread caller_;
    ix::WebSocket websocket_;

  public:
    ~Module() override {
        dns_fixture::record(dns_fixture::Event::module_destroyed);
    }
    agentluo::ModuleManifest manifest() const override {
        return {"ix_dns_fixture"};
    }
    void init(agentluo::ModuleContext& context) override {
        websocket_mode_ = agentluo::module_config(context).value("websocket", false);
    }
    void start() override {
        if (websocket_mode_) {
            websocket_.setUrl("ws://agentluo-dns-fixture.invalid:9/");
            websocket_.disableAutomaticReconnection();
            websocket_.setOnMessageCallback([](const ix::WebSocketMessagePtr&) {
            });
            websocket_.start(); // must propagate this lifecycle ResourceScope
        } else {
            caller_ = std::thread([this, identity = agentluo::current_resource_identity()] {
                agentluo::ResourceScope scope(identity);
                auto lookup = std::make_shared<ix::DNSLookup>("agentluo-dns-fixture.invalid", 9);
                std::string error;
                auto result = lookup->resolve(error, [this] {
                    return cancelled_.load();
                });
                dns_fixture::resolved(bool(result), !result && error == "cancellation requested");
            });
        }
    }
    void stop() override {
        cancelled_ = true;
        if (websocket_mode_)
            websocket_.stop();
        if (caller_.joinable())
            caller_.join();
    }
    void shutdown() override {
    }
};
}

// The linker wraps only calls in this test DSO, including the actual patched
// IX archive. No LD_PRELOAD, external DNS, NSS configuration or network timing.
extern "C" int __real_getaddrinfo(const char*, const char*, const addrinfo*, addrinfo**);
extern "C" int __wrap_getaddrinfo(const char* host, const char* service, const addrinfo* hints, addrinfo** result) {
    if (std::string(host) == "agentluo-dns-fixture.invalid") {
        dns_fixture::block_resolver(thread_tail);
        auto numeric_hints = *hints;
        numeric_hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV;
        return __real_getaddrinfo("127.0.0.1", service, &numeric_hints, result);
    }
    return __real_getaddrinfo(host, service, hints, result);
}

AGENTLUO_EXPORT_CONTRACT_MODULE(Module)
