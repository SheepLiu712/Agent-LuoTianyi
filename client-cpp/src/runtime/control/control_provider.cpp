#include "control_state.hpp"
#include <algorithm>
#include <stdexcept>
#include <thread>

namespace agentluo::runtime::control {
class ControlService final : public IKernelControlService {
  public:
    explicit ControlService(std::shared_ptr<State> state) : state_(std::move(state)) {}
    std::future<KernelControlResult> list(KernelControlOptions options) override {
        KernelModuleRequest request;
        request.options = options;
        return submit(Action::List, std::move(request));
    }
    std::future<KernelControlResult> load(KernelModuleRequest request) override {
        return submit(Action::Load, std::move(request));
    }
    std::future<KernelControlResult> unload(std::string id, KernelControlOptions options) override {
        return submit(Action::Unload, {std::move(id), {}, {}, options});
    }
    std::future<KernelControlResult> reload(KernelModuleRequest request) override {
        return submit(Action::Reload, std::move(request));
    }
    std::future<KernelControlResult> swap_provider(std::string old_id, KernelModuleRequest request) override {
        return submit(Action::SwapProvider, std::move(request), std::move(old_id));
    }
    std::future<KernelControlResult> unload_ui(KernelControlOptions options) override {
        return submit(Action::UnloadUi, {"ui_shell", {}, {}, options});
    }
    void submit_observed(Action action, KernelModuleRequest request,
                         std::shared_ptr<IKernelControlObserver> observer, std::string old_id) override {
        if (action == Action::UnloadUi)
            request.id = "ui_shell";
        // A null observer must not select the handoff privilege.
        if (!observer)
            return;
        (void)submit(action, std::move(request), std::move(old_id), std::move(observer));
    }
  private:
    std::shared_ptr<State> state_;
    std::future<KernelControlResult> submit(Action action, KernelModuleRequest module, std::string old_id = {},
                                             std::shared_ptr<IKernelControlObserver> observer = {}) {
        const auto identity = current_resource_identity();
        Request request{action, std::move(module), std::move(old_id), identity.owner, {}, identity, bool(observer)};
        return enqueue(state_, std::move(request), std::move(observer));
    }
};
} // namespace agentluo::runtime::control

namespace agentluo::runtime {
using namespace control;
constexpr const char* kHostOwner = "host";
struct KernelControlProvider::Impl {
    std::shared_ptr<State> state = std::make_shared<State>();
    ServiceRegistry& services;
    std::thread timer;
    std::mutex shutdown_mutex;
    bool registered{true};
    Impl(ModuleManager& manager, ServiceRegistry& registry, Policy policy) : services(registry) {
        state->manager = &manager;
        state->policy = std::move(policy);
        state->module_root = canonical_path(manager.runtime_paths().module_dir.empty()
            ? "modules" : manager.runtime_paths().module_dir);
        for (auto& root : state->policy.additional_module_roots)
            root = canonical_path(root.string());
        for (const auto& [subject, actions] : state->policy.capabilities) {
            (void)actions;
            if (!valid_id(subject))
                throw std::invalid_argument("invalid host capability subject");
        }
        ResourceScope scope({kHostOwner, {}});
        services.register_service<IKernelControlService>(std::make_shared<ControlService>(state));
        try {
            timer = std::thread([held = state] { expire_requests(held); });
        } catch (...) {
            {
                std::unique_lock lock(state->mutex);
                state->alive = false;
                state->manager = nullptr;
                while (!state->pending.empty())
                    finish(*state, lock, state->pending.begin()->first, result(Code::Stopped));
            }
            services.unregister_service<IKernelControlService>();
            throw;
        }
    }
    void shutdown() {
        if (in_observer_context(*state))
            throw std::logic_error("kernel control shutdown is not allowed inside its observer context");
        std::lock_guard shutdown_lock(shutdown_mutex);
        {
            std::unique_lock lock(state->mutex);
            state->alive = false;
            state->manager = nullptr;
            while (true) {
                const auto queued = std::find_if(state->pending.begin(), state->pending.end(), [](const auto& item) {
                    return item.second.phase == Pending::Phase::Queued;
                });
                if (queued == state->pending.end())
                    break;
                finish(*state, lock, queued->first, result(Code::Stopped));
            }
            state->changed.notify_all();
            state->changed.wait(lock, [&] { return state->executing == 0 && state->notifying == 0; });
        }
        if (timer.joinable())
            timer.join();
        if (registered) {
            ResourceScope scope({kHostOwner, {}});
            services.unregister_service<IKernelControlService>();
            registered = false;
        }
    }
};
KernelControlProvider::KernelControlProvider(ModuleManager& manager, ServiceRegistry& services, Policy policy)
    : impl_(std::make_unique<Impl>(manager, services, std::move(policy))) {}
KernelControlProvider::~KernelControlProvider() { shutdown(); }
void KernelControlProvider::shutdown() { impl_->shutdown(); }
std::vector<KernelControlAudit> KernelControlProvider::audit() const {
    std::lock_guard lock(impl_->state->mutex);
    return {impl_->state->audit.begin(), impl_->state->audit.end()};
}
}
