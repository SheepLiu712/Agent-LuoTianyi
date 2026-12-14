#pragma once
#include "control_provider.hpp"
#include <agentluo/kernel/resource_scope.hpp>
#include <condition_variable>
#include <deque>
#include <mutex>

namespace agentluo::runtime::control {
using Code = KernelControlCode;
using Action = KernelControlAction;
using Clock = std::chrono::steady_clock;
using Policy = KernelControlPolicy;
struct Request {
    Action action;
    KernelModuleRequest module;
    std::string old_id, subject;
    Clock::time_point deadline;
    ResourceIdentity identity;
    bool observed{};
};
struct Pending {
    enum class Phase { Queued, Running };
    Request request;
    std::promise<KernelControlResult> promise;
    Phase phase{Phase::Queued};
    std::shared_ptr<IKernelControlObserver> observer;
};
struct State {
    std::mutex mutex;
    std::condition_variable changed;
    bool alive{true};
    std::size_t executing{};
    std::size_t notifying{};
    std::uint64_t next_id{};
    ModuleManager* manager;
    Policy policy;
    std::filesystem::path module_root;
    std::map<std::uint64_t, Pending> pending;
    std::deque<KernelControlAudit> audit;
};

KernelControlResult result(Code code);
bool valid_id(const std::string& id);
Code authorize(const State&, const Request&);
std::filesystem::path canonical_path(const std::string& text);
std::string resolve_path(const State&, const Request&, const std::string& configured);
Code check_impact(ModuleManager&, const std::vector<ModuleInfo>&, const Request&, bool& handed_off);
bool render_host(const ModuleInfo&);
Code validate_payload(const KernelModuleRequest&);
KernelControlResult metadata(const std::vector<ModuleInfo>&);
KernelControlResult execute(State&, const Request&, ModuleManager&, bool& handed_off);
bool in_observer_context(const State&);
bool notify_started(State&, const Request&, const std::shared_ptr<IKernelControlObserver>&);
void release_observer(State&, const Request&, std::shared_ptr<IKernelControlObserver>&);
void finish(State&, std::unique_lock<std::mutex>&, std::uint64_t id, KernelControlResult);
std::future<KernelControlResult> enqueue(const std::shared_ptr<State>&, Request, std::shared_ptr<IKernelControlObserver>);
void expire_requests(const std::shared_ptr<State>&);
} // namespace agentluo::runtime::control
