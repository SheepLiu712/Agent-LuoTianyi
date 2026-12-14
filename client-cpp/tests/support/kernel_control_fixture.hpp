#pragma once
#include <control/control_provider.hpp>

namespace agentluo::test {
// Independent completion probe: no GUI, controller, renderer or codec dependencies.
struct KernelControlObserver final : IKernelControlObserver {
    std::function<bool()> on_started = [] { return true; };
    std::function<void(KernelControlResult)> on_completed;
    std::function<void()> on_released;
    ~KernelControlObserver() override {
        if (on_released)
            on_released();
    }
    bool started() override { return on_started(); }
    void completed(KernelControlResult result) override { on_completed(std::move(result)); }
};
// Declare after manager, before loading profile modules. Set real ResourceScope at call sites;
// pump manager.tick_all on the owner thread, then consume the returned future.
struct KernelControlFixture {
    runtime::KernelControlProvider provider;
    std::shared_ptr<IKernelControlService> service;
    KernelControlFixture(ModuleManager& manager, ServiceRegistry& services,
                             runtime::KernelControlPolicy policy = runtime::KernelControlPolicy::production())
        : provider(manager, services, std::move(policy)), service(services.find<IKernelControlService>()) {}
};
}
