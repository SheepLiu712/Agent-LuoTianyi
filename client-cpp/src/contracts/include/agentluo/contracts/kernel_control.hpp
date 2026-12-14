#pragma once
#include <nlohmann/json.hpp>
#include <chrono>
#include <atomic>
#include <future>
#include <memory>
#include <optional>
#include <string>
#include <vector>

namespace agentluo {
enum class KernelControlCode {
    Ok, Denied, InvalidRequest, InvalidPath, LimitExceeded, QueueFull, Expired,
    Cancelled, Stopped, NotLoaded, DependencyRequired, OperationFailed
};
struct KernelControlOptions {
    // Queue-start deadline measured from submission, inclusive range [1, 30000] milliseconds.
    // Once execution starts, load/stop is not interrupted; the future reports the actual result.
    std::chrono::milliseconds timeout{5000};
    // Optional caller lifetime: false cancels only this queued request, without granting authority.
    // Checked immediately before Running; changes after that boundary never replace the actual result.
    // A missing token means no caller cancellation. Ownership and timeout limits remain unchanged.
    std::shared_ptr<const std::atomic<bool>> request_alive;
};
struct KernelModuleRequest {
    std::string id;
    std::optional<std::string> path;
    // Absent and explicit empty object both preserve effective configuration.
    std::optional<nlohmann::json> config;
    KernelControlOptions options;
};
struct KernelProvidedService {
    std::string service_id;
    int interface_version{1};
};
struct KernelModuleMetadata {
    std::string id, state, path;
    std::vector<std::string> requires_mods, optional_mods, degraded;
    std::vector<KernelProvidedService> provides;
    std::string status_detail;
    bool render_host{};
};
struct KernelControlResult {
    KernelControlCode code{KernelControlCode::OperationFailed};
    // Fixed, host-authored text. Never contains request configuration or exception text.
    std::string detail;
    std::vector<KernelModuleMetadata> modules;
    bool ok() const { return code == KernelControlCode::Ok; }
};
enum class KernelControlAction { List, Load, Unload, Reload, SwapProvider, UnloadUi };
class IKernelControlObserver {
  public:
    // Callbacks and host-triggered observer release may submit asynchronous requests.
    // Synchronous shutdown of the same host from these contexts throws std::logic_error;
    // its owner must defer shutdown/destruction until outside the observer context.
    // Callbacks/destructors must return without waiting for owner work or host shutdown.
    virtual ~IKernelControlObserver() = default;
    // Detach independent completion from the old UI's cancellation set. False/throw rejects execution.
    virtual bool started() = 0;
    virtual void completed(KernelControlResult result) = 0;
};
class IKernelControlService {
  public:
    static constexpr const char* kServiceId = "agentluo.kernel_control.v1";
    virtual ~IKernelControlService() = default;
    // Identity is captured from ResourceScope, never supplied in a request.
    // Queued futures finish on execution, abandonment, queue timeout or host shutdown.
    // Running operations finish with their actual result, including during host shutdown.
    virtual std::future<KernelControlResult> list(KernelControlOptions options = {}) = 0;
    virtual std::future<KernelControlResult> load(KernelModuleRequest request) = 0;
    virtual std::future<KernelControlResult> unload(std::string id, KernelControlOptions options = {}) = 0;
    virtual std::future<KernelControlResult> reload(KernelModuleRequest request) = 0;
    virtual std::future<KernelControlResult> swap_provider(std::string old_id, KernelModuleRequest request) = 0;
    virtual std::future<KernelControlResult> unload_ui(KernelControlOptions options = {}) = 0;
    // Nonblocking handoff. Observer is retained through completion/destruction under the caller's DSO lease.
    // Available to ui_shell and debug_panel within their existing operation permissions.
    virtual void submit_observed(KernelControlAction action, KernelModuleRequest request,
                                 std::shared_ptr<IKernelControlObserver> observer, std::string old_id = {}) = 0;
};
}
