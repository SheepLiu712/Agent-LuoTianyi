#pragma once
#include <agentluo/contracts/kernel_control.hpp>
#include <agentluo/kernel/module_manager.hpp>
#include <map>
#include <memory>
#include <set>

namespace agentluo::runtime {
using KernelControlAction = agentluo::KernelControlAction;
struct KernelControlPolicy {
    static constexpr std::size_t kMaxPending = 128;
    static constexpr std::size_t kMaxAudit = 256;
    static constexpr std::size_t kMaxRequestBytes = 65536;
    static constexpr std::size_t kMaxIdBytes = 128;
    static constexpr std::size_t kMaxPathBytes = 4096;
    static constexpr std::size_t kMaxModules = 256;
    static constexpr std::size_t kMaxMetadataBytes = 256 * 1024;
    static constexpr std::size_t kMaxMetadataItems = 64;
    static constexpr auto kMaxTimeout = std::chrono::milliseconds{30000};
    std::map<std::string, std::set<KernelControlAction>> capabilities;
    // Additional trusted roots are host configuration, never consumer input.
    std::vector<std::filesystem::path> additional_module_roots;
    static KernelControlPolicy production();
};
struct KernelControlAudit {
    std::string subject;
    KernelControlAction action;
    std::string module;
    KernelControlCode code;
};
// Construct on the manager owner thread, before loading modules. Destroy before manager.
// shutdown cancels queued waiters and waits for running operations and in-flight observer notifications/releases.
// Call shutdown outside this provider's started/completed/host-triggered observer destruction contexts:
// synchronous reentry throws std::logic_error before changing state or acquiring the shutdown mutex.
// The owner must never destroy this host from its own observer context (the destructor cannot recover).
// Callbacks may submit asynchronous requests, but must not wait for owner work or for shutdown to finish.
class KernelControlProvider {
  public:
    KernelControlProvider(ModuleManager&, ServiceRegistry&, KernelControlPolicy = KernelControlPolicy::production());
    ~KernelControlProvider();
    KernelControlProvider(const KernelControlProvider&) = delete;
    KernelControlProvider& operator=(const KernelControlProvider&) = delete;
    void shutdown();
    std::vector<KernelControlAudit> audit() const;
  private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};
}
