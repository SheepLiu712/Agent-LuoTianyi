#include <agentluo/support/module_config.hpp>
#include <agentluo/contracts/abi.hpp>
#include "gate.hpp"
#include <agentluo/kernel/module_manager.hpp>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <dlfcn.h>
#include <thread>

namespace {
using namespace std::chrono_literals;
void require(bool condition, const char* message) {
    if (!condition) {
        std::fprintf(stderr, "IX DNS lifetime regression: %s\n", message);
        // A failing implementation can have a blocked thread in unmapped code.
        // Fail immediately, without invoking unsafe module/static destructors.
        std::fflush(stderr);
        std::_Exit(1);
    }
}
bool mapped() {
    auto* handle = dlopen(AGENTLUO_DNS_FIXTURE_PATH, RTLD_NOW | RTLD_NOLOAD);
    if (handle)
        dlclose(handle);
    return handle != nullptr;
}
void run(bool websocket, bool cancel) {
    dns_fixture::reset();
    require(!mapped(), "fixture was already mapped before load");
    agentluo::EventBus events;
    agentluo::ServiceRegistry services;
    agentluo::ModuleManager manager(events, services, ".", agentluo::validate_contracts_abi);
    const bool loaded = manager.load_module({"ix_dns_fixture", AGENTLUO_DNS_FIXTURE_PATH, agentluo::encode_module_config({{"websocket", websocket}})}).ok();
    require(loaded, manager.last_error().c_str());
    require(dns_fixture::wait(dns_fixture::Event::resolver_entered), "resolver was not entered");
    if (!cancel) {
        dns_fixture::release_resolver();
        require(dns_fixture::wait(dns_fixture::Event::resolve_done), "normal lookup did not complete");
        require(dns_fixture::succeeded(), "normal lookup did not return an address");
        require(!dns_fixture::was_cancelled(), "normal lookup was cancelled");
    }

    const auto start = std::chrono::steady_clock::now();
    const bool unloaded = manager.unload_module("ix_dns_fixture").ok();
    require(unloaded, manager.last_error().c_str());
    require(std::chrono::steady_clock::now() - start < 2s, "cancellation/unload blocked on DNS");
    require(manager.list_modules().empty(), "logical unload did not finish");
    require(dns_fixture::seen(dns_fixture::Event::module_destroyed), "module object was not destroyed");
    if (cancel) {
        require(!dns_fixture::seen(dns_fixture::Event::resolver_returned), "resolver was not held by the gate");
        if (!websocket) {
            require(dns_fixture::seen(dns_fixture::Event::resolve_done), "cancelled resolve did not return");
            require(dns_fixture::was_cancelled(), "resolve did not report cancellation");
            require(!dns_fixture::succeeded(), "cancelled resolve returned an address");
        }
    }
    require(mapped(), "DSO unmapped while DNS worker was still running");
    dns_fixture::release_resolver();
    require(dns_fixture::wait(dns_fixture::Event::exit_entered), "worker did not reach thread exit gate");
    // At this point the task returned AND kernel set finished, but pthread exit
    // destructors have not run. A completion-flag-only pin must fail this check.
    for (int i = 0; i < 16; ++i) {
        manager.tick_all(0);
        require(mapped(), "DSO unmapped before the worker truly exited/joined");
    }
    require(!dns_fixture::seen(dns_fixture::Event::tail_called), "exit gate did not hold the thread tail");
    dns_fixture::release_exit();
    require(dns_fixture::wait(dns_fixture::Event::tail_called), "DSO thread tail was not executed");

    const auto deadline = std::chrono::steady_clock::now() + 5s;
    while (mapped() && std::chrono::steady_clock::now() < deadline) {
        manager.tick_all(0);
        std::this_thread::sleep_for(1ms);
    }
    require(!mapped(), "completed DNS worker permanently pinned the DSO");
    std::printf("IX DNS lifetime: websocket=%d cancel=%d OK\n", websocket, cancel);
}
}

int main() {
    // Repeat real dlopen/dlclose cycles; the gate establishes ordering, not
    // sleeps, /etc/resolv.conf changes or an intentionally unresponsive server.
    for (int iteration = 0; iteration < 3; ++iteration) {
        run(false, true);
        run(true, true);
        run(false, false);
    }
}
