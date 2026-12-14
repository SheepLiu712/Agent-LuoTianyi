#include <agentluo/support/module_config.hpp>
#include "kernel_control_fixture.hpp"
#include <gtest/gtest.h>
#include <algorithm>
#include <atomic>
#include <fstream>
#include <stdexcept>
#include <thread>

namespace {
using namespace agentluo;
using Code = KernelControlCode;
using namespace std::chrono_literals;
class ProbeModule final : public IModule {
  public:
    explicit ProbeModule(std::string id, bool render = false) : id_(std::move(id)), render_(render) {}
    ModuleManifest manifest() const override {
        ModuleManifest value{id_};
        if (id_ == "alpha" || id_ == "beta")
            value.provides_services.push_back({"test.provider.v1"});
        if (render_)
            value.provides_services.push_back({"agentluo.render_overlay.v1"});
        return value;
    }
    void init(ModuleContext& context) override { configurations[id_] = agentluo::module_config(context); }
    void start() override {}
    void stop() override {}
    void shutdown() override {}
    static inline std::map<std::string, nlohmann::json> configurations;
  private:
    std::string id_;
    bool render_;
};
struct LifecycleGate {
    std::promise<void> entered, release;
    std::shared_future<void> released{release.get_future().share()};
    void block() {
        entered.set_value();
        released.wait();
    }
};
struct LifecycleCounts {
    std::atomic<unsigned> initialized{}, stopped{};
};
class ManifestProbe final : public IModule {
  public:
    ManifestProbe(ModuleManifest manifest, std::shared_ptr<LifecycleCounts> counts,
                  std::shared_ptr<LifecycleGate> init_gate = {}, std::shared_ptr<LifecycleGate> stop_gate = {})
        : manifest_(std::move(manifest)), counts_(std::move(counts)),
          init_gate_(std::move(init_gate)), stop_gate_(std::move(stop_gate)) {}
    ModuleManifest manifest() const override { return manifest_; }
    void init(ModuleContext&) override {
        if (init_gate_)
            init_gate_->block();
        ++counts_->initialized;
    }
    void start() override {}
    void stop() override {
        if (stop_gate_)
            stop_gate_->block();
        ++counts_->stopped;
    }
    void shutdown() override {}
  private:
    ModuleManifest manifest_;
    std::shared_ptr<LifecycleCounts> counts_;
    std::shared_ptr<LifecycleGate> init_gate_, stop_gate_;
};
class KernelControlTest : public testing::Test {
  protected:
    EventBus events;
    ServiceRegistry services;
    ModuleManager manager{events, services};
    test::KernelControlFixture host{manager, services};
    void SetUp() override {
        for (const auto* id : {"alpha", "beta", "ui_shell", "diagnostics", "local_ipc", "render"})
            manager.register_factory(id, [name = std::string(id)] { return new ProbeModule(name, name == "render"); });
        ASSERT_TRUE(manager.load_modules(agentluo::parse_module_specs({{"modules", nlohmann::json::array({
            {{"id", "alpha"}, {"config", {{"token", "secret-alpha"}}}},
            {{"id", "beta"}, {"enabled", false}, {"config", {{"token", "secret-beta"}}}}
        })}})));
    }
    KernelControlResult pump(std::future<KernelControlResult> future) {
        manager.tick_all(0);
        if (future.wait_for(1s) != std::future_status::ready) {
            ADD_FAILURE() << "owner request did not finish";
            host.provider.shutdown();
        }
        return future.get();
    }
};
TEST_F(KernelControlTest, OwnerRequestsPreserveEffectiveAndDisabledCandidateConfiguration) {
    ResourceScope scope({"ui_shell", {}});
    auto listing = host.service->list();
    EXPECT_EQ(listing.wait_for(0ms), std::future_status::timeout);
    auto output = pump(std::move(listing));
    ASSERT_TRUE(output.ok());
    ASSERT_EQ(output.modules.size(), 1u);
    EXPECT_EQ(output.modules.front().id, "alpha");
    ASSERT_EQ(output.modules.front().provides.size(), 1u);
    EXPECT_EQ(output.modules.front().provides.front().service_id, "test.provider.v1");
    EXPECT_EQ(output.modules.front().provides.front().interface_version, 1);
    EXPECT_EQ(output.modules.front().status_detail.find("secret"), std::string::npos);
    EXPECT_TRUE(pump(host.service->reload({"alpha", {}, nlohmann::json::object()})).ok());
    EXPECT_EQ(ProbeModule::configurations["alpha"]["token"], "secret-alpha");
    EXPECT_TRUE(pump(host.service->reload({"alpha", {}, nlohmann::json{{"mode", "override"}}})).ok());
    EXPECT_EQ(ProbeModule::configurations["alpha"]["mode"], "override");
    EXPECT_TRUE(pump(host.service->swap_provider("alpha", {"beta"})).ok());
    EXPECT_EQ(ProbeModule::configurations["beta"]["token"], "secret-beta");
    EXPECT_TRUE(pump(host.service->unload("beta")).ok());
    EXPECT_TRUE(pump(host.service->load({"alpha"})).ok());
    EXPECT_EQ(ProbeModule::configurations["alpha"]["mode"], "override");
}
TEST_F(KernelControlTest, IdentityAndSeparateSelfProtection) {
    EXPECT_EQ(host.service->unload("alpha").get().code, Code::Denied);
    {
        ResourceScope forged({"ui_shell-principal=host", {}});
        EXPECT_EQ(host.service->load({"beta"}).get().code, Code::Denied);
        EXPECT_EQ(host.service->list().get().code, Code::Denied);
    }
    for (const auto* subject : {"ui_shell", "diagnostics", "local_ipc"}) {
        ResourceScope scope({subject, {}});
        EXPECT_EQ(host.service->unload(subject).get().code, Code::Denied);
        EXPECT_EQ(host.service->reload({subject}).get().code, Code::Denied);
        EXPECT_EQ(host.service->swap_provider(subject, {"beta"}).get().code, Code::Denied);
        EXPECT_EQ(host.service->unload("kernel").get().code, Code::Denied);
        EXPECT_EQ(host.service->unload("host").get().code, Code::Denied);
        if (std::string(subject) != "ui_shell")
            EXPECT_EQ(host.service->unload_ui().get().code, Code::Denied);
    }
    ASSERT_TRUE(manager.load_module({"ui_shell"}));
    ResourceScope scope({"ui_shell", {}});
    EXPECT_TRUE(pump(host.service->unload_ui()).ok());
    EXPECT_TRUE(pump(host.service->load({"render"})).ok());
    EXPECT_EQ(pump(host.service->unload("render")).code, Code::Denied);
    EXPECT_EQ(pump(host.service->reload({"render"})).code, Code::Denied);
    EXPECT_EQ(pump(host.service->swap_provider("render", {"beta"})).code, Code::Denied);
}
TEST_F(KernelControlTest, InvalidInputHasNoLifecycleSideEffects) {
    ResourceScope scope({"local_ipc", {}});
    for (const auto& id : {std::string{}, std::string("../beta"), std::string("a\0b", 3), std::string(129, 'a')})
        EXPECT_EQ(host.service->load({id}).get().code, Code::InvalidRequest);
    for (const auto& path : {std::string("../escape.so"), std::string("bad\0path", 8),
                             std::string(4097, 'a'),
                             (std::filesystem::temp_directory_path() / "escape.so").string()})
        EXPECT_EQ(pump(host.service->load({"beta", path})).code, Code::InvalidPath);
    EXPECT_EQ(host.service->load({"beta", {}, nlohmann::json{{"token", std::string(65536, 's')}}}).get().code,
              Code::LimitExceeded);
    EXPECT_EQ(host.service->list({0ms}).get().code, Code::InvalidRequest);
    EXPECT_EQ(host.service->list({30001ms}).get().code, Code::InvalidRequest);
    ASSERT_EQ(manager.list_modules().size(), 1u);
    EXPECT_EQ(manager.list_modules().front().manifest.id, "alpha");
}
TEST_F(KernelControlTest, CallerCancellationRejectsQueuedLoadBeforeAnyLifecycleSideEffects) {
    auto counts = std::make_shared<LifecycleCounts>();
    manager.register_factory("cancel_target", [counts] {
        return new ManifestProbe(ModuleManifest{"cancel_target"}, counts);
    });
    auto alive = std::make_shared<std::atomic<bool>>(true);
    ResourceScope scope({"local_ipc", {}});
    KernelModuleRequest request{"cancel_target"};
    request.options.request_alive = alive;
    auto queued = host.service->load(request);
    EXPECT_EQ(queued.wait_for(0ms), std::future_status::timeout);
    *alive = false;
    EXPECT_EQ(pump(std::move(queued)).code, Code::Cancelled);
    EXPECT_EQ(counts->initialized.load(), 0u);
    EXPECT_EQ(counts->stopped.load(), 0u);
    EXPECT_EQ(manager.list_modules().size(), 1u);
    // An already-cancelled token fails synchronously; it does not enqueue or gain authority.
    auto cancelled = host.service->load(request);
    ASSERT_EQ(cancelled.wait_for(0ms), std::future_status::ready);
    EXPECT_EQ(cancelled.get().code, Code::Cancelled);
    *alive = true;
    EXPECT_TRUE(pump(host.service->load(request)).ok());
    EXPECT_EQ(counts->initialized.load(), 1u);
    const auto audit = host.provider.audit();
    ASSERT_EQ(audit.size(), 3u);
    for (const auto& entry : audit) {
        EXPECT_EQ(entry.subject, "local_ipc");
        EXPECT_EQ(entry.module, "cancel_target");
    }
    EXPECT_EQ(audit[0].code, Code::Cancelled);
    EXPECT_EQ(audit[1].code, Code::Cancelled);
    EXPECT_EQ(audit[2].code, Code::Ok);
}

TEST_F(KernelControlTest, PendingBoundQueueAbandonmentAndShutdownWithoutTicks) {
    ResourceScope scope({"ui_shell", {}});
    std::vector<std::future<KernelControlResult>> futures;
    for (std::size_t i = 0; i < agentluo::runtime::KernelControlPolicy::kMaxPending; ++i)
        futures.push_back(host.service->list());
    EXPECT_EQ(host.service->list().get().code, Code::QueueFull);
    manager.unload_all();
    for (auto& future : futures) {
        ASSERT_EQ(future.wait_for(1s), std::future_status::ready);
        EXPECT_EQ(future.get().code, Code::Cancelled);
    }
    auto pending = host.service->list();
    host.provider.shutdown();
    ASSERT_EQ(pending.wait_for(0ms), std::future_status::ready);
    EXPECT_EQ(pending.get().code, Code::Stopped);
    EXPECT_FALSE(services.contains(IKernelControlService::kServiceId));
    EXPECT_EQ(host.service->load({"beta"}).get().code, Code::Stopped);
    manager.tick_all(0);
}
TEST_F(KernelControlTest, OwnerQueueFullIsExplicitAndTimeoutNeedsNoTick) {
    bool full = false;
    for (std::size_t i = 0; i < 4096; ++i) {
        try { manager.post([] {}); }
        catch (const std::length_error&) { full = true; break; }
    }
    ASSERT_TRUE(full);
    ResourceScope scope({"local_ipc", {}});
    EXPECT_EQ(host.service->list().get().code, Code::QueueFull);
    manager.tick_all(0);
    auto expired = host.service->load({"beta", {}, {}, {1ms}});
    ASSERT_EQ(expired.wait_for(1s), std::future_status::ready);
    EXPECT_EQ(expired.get().code, Code::Expired);
    manager.tick_all(0);
    EXPECT_EQ(manager.list_modules().size(), 1u);
}
TEST_F(KernelControlTest, ConcurrentShutdownAndBoundedRedactedAudit) {
    {
        ResourceScope scope({"unknown-secret-token", {}});
        for (std::size_t i = 0; i < agentluo::runtime::KernelControlPolicy::kMaxAudit + 1; ++i)
            EXPECT_EQ(host.service->load({"invalid secret", {}, nlohmann::json{{"token", "credential"}}}).get().code,
                      Code::Denied);
    }
    auto entries = host.provider.audit();
    ASSERT_EQ(entries.size(), agentluo::runtime::KernelControlPolicy::kMaxAudit);
    for (const auto& entry : entries) {
        EXPECT_EQ(entry.subject, "unknown");
        EXPECT_EQ(entry.module, "invalid");
    }
    std::vector<std::future<KernelControlResult>> futures;
    std::thread caller([&] {
        ResourceScope scope({"local_ipc", {}});
        for (int i = 0; i < 100; ++i)
            futures.push_back(host.service->list());
    });
    host.provider.shutdown();
    caller.join();
    for (auto& future : futures) {
        ASSERT_EQ(future.wait_for(0ms), std::future_status::ready);
        EXPECT_EQ(future.get().code, Code::Stopped);
    }
}
void check_running_operation(bool slow_stop, bool close_while_running) {
    EventBus events;
    ServiceRegistry services;
    ModuleManager manager(events, services);
    test::KernelControlFixture host(manager, services);
    auto gate = std::make_shared<LifecycleGate>();
    auto counts = std::make_shared<LifecycleCounts>();
    manager.register_factory("slow", [=] {
        return new ManifestProbe(ModuleManifest{"slow"}, counts,
                                 slow_stop ? nullptr : gate, slow_stop ? gate : nullptr);
    });
    if (slow_stop)
        ASSERT_TRUE(manager.load_module({"slow"}));
    auto entered = gate->entered.get_future();
    ResourceScope scope({"local_ipc", {}});
    auto alive = std::make_shared<std::atomic<bool>>(true);
    const KernelControlOptions options{200ms, alive};
    auto operation = slow_stop ? host.service->unload("slow", options)
                               : host.service->load({"slow", {}, {}, options});
    auto queued = host.service->list();
    bool entered_in_time = false;
    bool stayed_running = false;
    bool shutdown_waited = false;
    bool queued_stopped = false;
    std::thread observer([&] {
        entered_in_time = entered.wait_for(1s) == std::future_status::ready;
        // This handshake happens inside init/stop: the provider is already Running.
        if (entered_in_time)
            *alive = false;
        std::future<void> closing;
        if (entered_in_time && close_while_running) {
            closing = std::async(std::launch::async, [&] { host.provider.shutdown(); });
            queued_stopped = queued.wait_for(1s) == std::future_status::ready &&
                queued.get().code == Code::Stopped;
        }
        // Beyond the queue deadline: neither timer nor shutdown may finish a running operation.
        stayed_running = operation.wait_for(300ms) == std::future_status::timeout;
        if (closing.valid())
            shutdown_waited = closing.wait_for(0ms) == std::future_status::timeout;
        gate->release.set_value();
        if (closing.valid())
            closing.get();
    });
    manager.tick_all(0);
    observer.join();
    EXPECT_TRUE(entered_in_time);
    EXPECT_TRUE(stayed_running);
    EXPECT_EQ(operation.get().code, Code::Ok);
    EXPECT_EQ(counts->initialized.load(), 1u);
    EXPECT_EQ(counts->stopped.load(), slow_stop ? 1u : 0u);
    EXPECT_EQ(manager.list_modules().size(), slow_stop ? 0u : 1u);
    if (close_while_running) {
        EXPECT_TRUE(shutdown_waited);
        EXPECT_TRUE(queued_stopped);
    } else {
        EXPECT_TRUE(queued.get().ok());
    }
    const auto audit = host.provider.audit();
    const auto action = slow_stop ? agentluo::runtime::KernelControlAction::Unload
                                  : agentluo::runtime::KernelControlAction::Load;
    ASSERT_EQ(std::count_if(audit.begin(), audit.end(), [&](const auto& entry) {
        return entry.action == action && entry.module == "slow" && entry.code == Code::Ok;
    }), 1);
}
TEST(KernelControlRunning, SlowInitOutlivesQueueDeadline) {
    check_running_operation(false, false);
}
TEST(KernelControlRunning, ShutdownWaitsForSlowStopAndKeepsActualResult) {
    check_running_operation(true, true);
}
TEST(KernelControlLimits, CountPreflightAndLoadAdmission) {
    using Policy = agentluo::runtime::KernelControlPolicy;
    EventBus events;
    ServiceRegistry services;
    ModuleManager manager(events, services);
    test::KernelControlFixture host(manager, services);
    auto counts = std::make_shared<LifecycleCounts>();
    auto modules = nlohmann::json::array();
    for (std::size_t i = 0; i < Policy::kMaxModules; ++i) {
        const auto id = "probe_" + std::to_string(i);
        manager.register_factory(id, [=] { return new ManifestProbe(ModuleManifest{id}, counts); });
        modules.push_back({{"id", id}});
    }
    manager.register_factory("extra", [=] { return new ManifestProbe(ModuleManifest{"extra"}, counts); });
    ASSERT_TRUE(manager.load_modules(agentluo::parse_module_specs({{"modules", modules}})));
    EXPECT_NO_THROW(manager.list_modules(Policy::kMaxModules, Policy::kMaxMetadataBytes));
    EXPECT_THROW(manager.list_modules(Policy::kMaxModules - 1, Policy::kMaxMetadataBytes), std::length_error);
    ResourceScope scope({"local_ipc", {}});
    auto rejected = host.service->load({"extra"});
    manager.tick_all(0);
    EXPECT_EQ(rejected.get().code, Code::LimitExceeded);
    EXPECT_EQ(counts->initialized.load(), Policy::kMaxModules);
    auto reload = host.service->reload({"probe_0"});
    manager.tick_all(0);
    EXPECT_EQ(reload.get().code, Code::Ok);
    // A host-loaded excess module proves the provider uses the manager's count preflight too.
    ASSERT_TRUE(manager.load_module({"extra"}));
    EXPECT_THROW(manager.list_modules(Policy::kMaxModules, Policy::kMaxMetadataBytes), std::length_error);
    auto listing = host.service->list();
    manager.tick_all(0);
    EXPECT_EQ(listing.get().code, Code::LimitExceeded);
}
TEST(KernelControlLimits, LargeManifestIsRejectedBeforeSnapshotConstruction) {
    using Policy = agentluo::runtime::KernelControlPolicy;
    EventBus events;
    ServiceRegistry services;
    ModuleManager manager(events, services);
    test::KernelControlFixture host(manager, services);
    auto counts = std::make_shared<LifecycleCounts>();
    ModuleManifest large{"large"};
    large.version.assign(Policy::kMaxMetadataBytes, 'v');
    manager.register_factory("large", [=] { return new ManifestProbe(large, counts); });
    ASSERT_TRUE(manager.load_module({"large"}));
    EXPECT_THROW(manager.list_modules(Policy::kMaxModules, Policy::kMaxMetadataBytes), std::length_error);
    EXPECT_THROW(manager.list_modules(Policy::kMaxModules, 0), std::length_error);
    EXPECT_THROW(manager.list_modules(Policy::kMaxModules, sizeof(ModuleInfo)), std::length_error);
    ResourceScope scope({"local_ipc", {}});
    auto listing = host.service->list();
    auto reload = host.service->reload({"large"});
    manager.tick_all(0);
    EXPECT_EQ(listing.get().code, Code::LimitExceeded);
    EXPECT_EQ(reload.get().code, Code::LimitExceeded);
    EXPECT_EQ(counts->initialized.load(), 1u);
    EXPECT_EQ(counts->stopped.load(), 0u);
}
TEST(KernelControlLimits, NestedServiceMetadataIsIncludedInPreflight) {
    using Policy = agentluo::runtime::KernelControlPolicy;
    EventBus events;
    ServiceRegistry services;
    ModuleManager manager(events, services);
    test::KernelControlFixture host(manager, services);
    auto counts = std::make_shared<LifecycleCounts>();
    ModuleManifest nested{"nested"};
    nested.provides_services.push_back({std::string(Policy::kMaxMetadataBytes, 's')});
    nested.service_dependencies.push_back({"missing.optional.v1", 1, false});
    manager.register_factory("nested", [=] { return new ManifestProbe(nested, counts); });
    ASSERT_TRUE(manager.load_module({"nested"}));
    EXPECT_THROW(manager.list_modules(Policy::kMaxModules, Policy::kMaxMetadataBytes), std::length_error);
    ResourceScope scope({"local_ipc", {}});
    auto listing = host.service->list();
    manager.tick_all(0);
    EXPECT_EQ(listing.get().code, Code::LimitExceeded);
    EXPECT_EQ(counts->initialized.load(), 1u);
    EXPECT_EQ(counts->stopped.load(), 0u);
}
TEST(KernelControlProtection, OptionalConsumerInitiatorCannotBeRestartedByReloadOrSwap) {
    EventBus events;
    ServiceRegistry services;
    ModuleManager manager(events, services);
    test::KernelControlFixture host(manager, services);
    auto counts = std::make_shared<LifecycleCounts>();
    auto provider_counts = std::make_shared<LifecycleCounts>();
    for (const auto* id : {"alpha", "beta"})
        manager.register_factory(id, [name = std::string(id), provider_counts] {
            ModuleManifest manifest{name};
            manifest.provides_services.push_back({"test.provider.v1"});
            return new ManifestProbe(std::move(manifest), provider_counts);
        });
    ModuleManifest ui{"ui_shell"};
    ui.optional_mods.push_back("alpha");
    manager.register_factory("ui_shell", [=] { return new ManifestProbe(ui, counts); });
    ASSERT_TRUE(manager.load_module({"alpha"}));
    ASSERT_TRUE(manager.load_module({"ui_shell"}));
    ResourceScope scope({"ui_shell", {}});
    auto reload = host.service->reload({"alpha"});
    auto swap = host.service->swap_provider("alpha", {"beta"});
    manager.tick_all(0);
    EXPECT_EQ(reload.get().code, Code::Denied);
    EXPECT_EQ(swap.get().code, Code::Denied);
    EXPECT_EQ(counts->initialized.load(), 1u);
    EXPECT_EQ(counts->stopped.load(), 0u);
    EXPECT_EQ(provider_counts->initialized.load(), 1u);
    EXPECT_EQ(provider_counts->stopped.load(), 0u);
    const auto loaded = manager.list_modules();
    EXPECT_EQ(loaded.size(), 2u);
    EXPECT_EQ(loaded.front().manifest.id, "alpha");
    EXPECT_FALSE(manager.module_configuration("beta").has_value());
}
TEST(KernelControlLifetime, RetainedServiceSurvivesManagerDestruction) {
    std::shared_ptr<IKernelControlService> retained;
    {
        EventBus events;
        ServiceRegistry services;
        ModuleManager manager(events, services);
        test::KernelControlFixture host(manager, services);
        retained = host.service;
    }
    ResourceScope scope({"ui_shell", {}});
    EXPECT_EQ(retained->list().get().code, Code::Stopped);
}
TEST(KernelControlPaths, SymlinkEscapeAndExplicitHostRoots) {
    const auto unique = std::to_string(std::chrono::steady_clock::now().time_since_epoch().count());
    const auto root = std::filesystem::temp_directory_path() / ("agentluo-control-" + unique);
    const auto modules = root / "modules";
    const auto outside = root / "outside";
    std::filesystem::create_directories(modules);
    std::filesystem::create_directories(outside);
    struct Cleanup {
        std::filesystem::path root;
        ~Cleanup() {
            if (root.parent_path() == std::filesystem::temp_directory_path() &&
                root.filename().string().starts_with("agentluo-control-")) {
                std::error_code error;
                std::filesystem::remove_all(root, error);
            }
        }
    } cleanup{root};
    EventBus events;
    ServiceRegistry services;
    ModuleManager manager(events, services, modules);
    RuntimePaths paths;
    paths.module_dir = modules.string();
    manager.set_runtime_paths(paths);
    auto policy = agentluo::runtime::KernelControlPolicy::production();
    policy.additional_module_roots.push_back(outside);
    test::KernelControlFixture host(manager, services, std::move(policy));
    ResourceScope scope({"local_ipc", {}});
    // A missing file in a trusted custom root gets as far as the loader, rather than a path rejection.
    auto custom = host.service->load({"candidate", (outside / "missing.so").string()});
    manager.tick_all(0);
    EXPECT_EQ(custom.get().code, Code::OperationFailed);
    std::ofstream(outside / "escape.so") << "not a shared library";
    std::error_code error;
    std::filesystem::create_symlink(outside / "escape.so", modules / "escape.so", error);
    if (error)
        GTEST_SKIP() << "filesystem does not support unprivileged symlink creation";
    auto escaped = host.service->load({"candidate", (modules / "escape.so").string()});
    manager.tick_all(0);
    EXPECT_EQ(escaped.get().code, Code::InvalidPath);
    EXPECT_TRUE(manager.list_modules().empty());
}
TEST(KernelControlObserved, UiHandoffPrecedesStopAndCompletesReloadAndSwap) {
    for (const bool swap : {false, true}) {
        EventBus events;
        ServiceRegistry services;
        ModuleManager manager(events, services);
        test::KernelControlFixture host(manager, services);
        auto provider_counts = std::make_shared<LifecycleCounts>();
        auto ui_counts = std::make_shared<LifecycleCounts>();
        for (const auto* id : {"alpha", "beta"})
            manager.register_factory(id, [name = std::string(id), provider_counts] {
                ModuleManifest manifest{name};
                manifest.provides_services.push_back({"test.provider.v1"});
                return new ManifestProbe(manifest, provider_counts);
            });
        ModuleManifest ui{"ui_shell"};
        ui.service_dependencies.push_back({"test.provider.v1", 1, false});
        manager.register_factory("ui_shell", [=] { return new ManifestProbe(ui, ui_counts); });
        ASSERT_TRUE(manager.load_module({"alpha"}));
        ASSERT_TRUE(manager.load_module({"ui_shell"}));
        ResourceScope scope({"ui_shell", {}});
        bool detached = false;
        std::promise<KernelControlResult> completion;
        auto completed = completion.get_future();
        auto observer = std::make_shared<test::KernelControlObserver>();
        observer->on_started = [&] {
            EXPECT_EQ(ui_counts->stopped.load(), 0u);
            EXPECT_EQ(current_resource_identity().owner, "ui_shell");
            detached = true;
            return true;
        };
        observer->on_completed = [&](KernelControlResult output) {
            EXPECT_TRUE(detached);
            EXPECT_EQ(ui_counts->stopped.load(), 1u);
            EXPECT_EQ(current_resource_identity().owner, "ui_shell");
            completion.set_value(std::move(output));
        };
        host.service->submit_observed(swap ? KernelControlAction::SwapProvider : KernelControlAction::Reload,
                                      {swap ? "beta" : "alpha"}, observer, swap ? "alpha" : "");
        auto stale = host.service->list();
        manager.tick_all(0);
        ASSERT_EQ(completed.wait_for(0ms), std::future_status::ready);
        EXPECT_TRUE(completed.get().ok());
        EXPECT_EQ(stale.get().code, Code::Cancelled);
        EXPECT_EQ(ui_counts->initialized.load(), 2u);
    }
}
TEST_F(KernelControlTest, ObservedQueuedCompletionExpiryCancellationShutdownAndDsoLease) {
    for (const auto expected : {Code::Expired, Code::Cancelled, Code::Stopped}) {
        auto library = std::make_shared<int>(1);
        std::weak_ptr<int> weak = library;
        std::promise<KernelControlResult> completion;
        auto completed = completion.get_future();
        std::promise<void> released;
        auto release_done = released.get_future();
        {
            ResourceScope scope({"ui_shell", library});
            auto observer = std::make_shared<test::KernelControlObserver>();
            observer->on_started = [] { ADD_FAILURE() << "queued request started"; return false; };
            observer->on_completed = [&](KernelControlResult output) {
                EXPECT_FALSE(weak.expired());
                EXPECT_EQ(current_resource_identity().owner, "ui_shell");
                completion.set_value(std::move(output));
            };
            observer->on_released = [&] {
                EXPECT_FALSE(weak.expired());
                EXPECT_EQ(current_resource_identity().owner, "ui_shell");
                released.set_value();
            };
            KernelModuleRequest request;
            request.options.timeout = expected == Code::Expired ? 1ms : 5000ms;
            host.service->submit_observed(KernelControlAction::List, request, observer);
        }
        library.reset();
        if (expected == Code::Cancelled)
            manager.unload_all();
        if (expected == Code::Stopped)
            host.provider.shutdown();
        ASSERT_EQ(completed.wait_for(1s), std::future_status::ready);
        EXPECT_EQ(completed.get().code, expected);
        ASSERT_EQ(release_done.wait_for(1s), std::future_status::ready);
        // Expiry leaves an inert queue lease, not an observer or DSO lease.
        manager.tick_all(0);
        if (expected != Code::Expired)
            EXPECT_TRUE(weak.expired());
    }
}
TEST(KernelControlObserved, RunningObserverKeepsActualResultBeyondDeadline) {
    EventBus events;
    ServiceRegistry services;
    ModuleManager manager(events, services);
    test::KernelControlFixture host(manager, services);
    auto gate = std::make_shared<LifecycleGate>();
    auto counts = std::make_shared<LifecycleCounts>();
    manager.register_factory("slow", [=] {
        return new ManifestProbe(ModuleManifest{"slow"}, counts, gate);
    });
    auto entered = gate->entered.get_future();
    std::promise<KernelControlResult> completion;
    auto completed = completion.get_future();
    auto observer = std::make_shared<test::KernelControlObserver>();
    bool started = false;
    observer->on_started = [&] { started = true; return true; };
    observer->on_completed = [&](KernelControlResult output) { completion.set_value(std::move(output)); };
    ResourceScope scope({"ui_shell", {}});
    host.service->submit_observed(KernelControlAction::Load, {"slow", {}, {}, {200ms}}, observer);
    bool running = false;
    std::thread release([&] {
        if (entered.wait_for(1s) == std::future_status::ready)
            running = completed.wait_for(300ms) == std::future_status::timeout;
        gate->release.set_value();
    });
    manager.tick_all(0);
    release.join();
    EXPECT_TRUE(started);
    EXPECT_TRUE(running);
    EXPECT_TRUE(completed.get().ok());
    EXPECT_EQ(counts->initialized.load(), 1u);
}
TEST_F(KernelControlTest, ObservedRejectsFailedStartAndIsolatesCompletionExceptionsAndReentry) {
    ResourceScope scope({"ui_shell", {}});
    auto observer = std::make_shared<test::KernelControlObserver>();
    std::promise<KernelControlResult> completion;
    auto completed = completion.get_future();
    observer->on_started = []() -> bool { throw std::runtime_error("private"); };
    observer->on_completed = [&](KernelControlResult output) { completion.set_value(std::move(output)); };
    host.service->submit_observed(KernelControlAction::Unload, {"alpha"}, observer);
    manager.tick_all(0);
    EXPECT_EQ(completed.get().code, Code::Denied);
    EXPECT_EQ(manager.list_modules().size(), 1u);
    std::future<KernelControlResult> reentrant;
    observer->on_started = [&] { reentrant = host.service->list(); return true; };
    observer->on_completed = [](KernelControlResult) { throw std::runtime_error("secret"); };
    host.service->submit_observed(KernelControlAction::List, {}, observer);
    auto following = host.service->list();
    manager.tick_all(0);
    EXPECT_TRUE(following.get().ok());
    EXPECT_EQ(reentrant.wait_for(0ms), std::future_status::timeout);
    manager.tick_all(0);
    EXPECT_TRUE(reentrant.get().ok());
    const auto audit = host.provider.audit();
    EXPECT_TRUE(std::any_of(audit.begin(), audit.end(), [](const auto& entry) {
        return entry.code == Code::OperationFailed;
    }));
}
TEST_F(KernelControlTest, ObservedDoesNotExpandOtherSubjectsOrProtectedModuleAuthority) {
    for (const auto* subject : {"diagnostics", "local_ipc", "ui_shell"}) {
        ResourceScope scope({subject, {}});
        for (const auto* id : {"kernel", "host", "ui_shell"}) {
            std::promise<KernelControlResult> completion;
            auto completed = completion.get_future();
            auto observer = std::make_shared<test::KernelControlObserver>();
            observer->on_started = [] { ADD_FAILURE(); return true; };
            observer->on_completed = [&](KernelControlResult output) { completion.set_value(std::move(output)); };
            host.service->submit_observed(KernelControlAction::Reload, {id}, observer);
            EXPECT_EQ(completed.get().code, Code::Denied);
        }
    }
}
TEST_F(KernelControlTest, OwnerObserverRejectsShutdownInStartedCompletedAndDestruction) {
    ResourceScope scope({"ui_shell", {}});
    auto library = std::make_shared<int>(1);
    unsigned rejected = 0;
    auto reject_shutdown = [&] {
        EXPECT_EQ(current_resource_identity().owner, "ui_shell");
        EXPECT_EQ(current_resource_identity().library, library);
        try {
            host.provider.shutdown();
            ADD_FAILURE() << "observer shutdown was not rejected";
        } catch (const std::logic_error& error) {
            EXPECT_STREQ(error.what(), "kernel control shutdown is not allowed inside its observer context");
            ++rejected;
        } catch (...) {
            ADD_FAILURE() << "shutdown threw an unexpected exception type";
        }
        EXPECT_TRUE(services.contains(IKernelControlService::kServiceId));
    };
    std::future<KernelControlResult> reentrant;
    std::promise<KernelControlResult> completion;
    auto completed = completion.get_future();
    auto observer = std::make_shared<test::KernelControlObserver>();
    observer->on_started = [&] { reject_shutdown(); return true; };
    observer->on_completed = [&](KernelControlResult output) {
        reject_shutdown();
        reentrant = host.service->list();
        completion.set_value(std::move(output));
    };
    observer->on_released = reject_shutdown;
    {
        ResourceScope submission({"ui_shell", library});
        host.service->submit_observed(KernelControlAction::List, {}, std::move(observer));
    }
    manager.tick_all(0);
    ASSERT_EQ(completed.wait_for(0ms), std::future_status::ready);
    EXPECT_TRUE(completed.get().ok());
    EXPECT_EQ(rejected, 3u);
    ASSERT_TRUE(reentrant.valid());
    EXPECT_EQ(reentrant.wait_for(0ms), std::future_status::timeout);
    manager.tick_all(0);
    EXPECT_TRUE(reentrant.get().ok());
    // RAII restored the context: outside shutdown must succeed on this same thread.
    EXPECT_NO_THROW(host.provider.shutdown());
    EXPECT_FALSE(services.contains(IKernelControlService::kServiceId));
    EXPECT_EQ(host.service->list().get().code, Code::Stopped);
}
TEST_F(KernelControlTest, TimeoutObserverRejectsShutdownWithoutSelfJoinAndCanSubmitAgain) {
    const auto owner = std::this_thread::get_id();
    auto library = std::make_shared<int>(1);
    std::promise<KernelControlResult> completion;
    auto completed = completion.get_future();
    std::promise<void> released;
    auto release_done = released.get_future();
    std::future<KernelControlResult> reentrant;
    auto observer = std::make_shared<test::KernelControlObserver>();
    observer->on_started = [] { ADD_FAILURE() << "expired request started"; return false; };
    observer->on_completed = [&](KernelControlResult output) {
        EXPECT_NE(std::this_thread::get_id(), owner);
        EXPECT_EQ(current_resource_identity().owner, "ui_shell");
        EXPECT_EQ(current_resource_identity().library, library);
        EXPECT_THROW(host.provider.shutdown(), std::logic_error);
        reentrant = host.service->list();
        completion.set_value(std::move(output));
    };
    observer->on_released = [&] {
        EXPECT_EQ(current_resource_identity().library, library);
        EXPECT_THROW(host.provider.shutdown(), std::logic_error);
        released.set_value();
    };
    {
        ResourceScope scope({"ui_shell", library});
        KernelModuleRequest request;
        request.options.timeout = 1ms;
        host.service->submit_observed(KernelControlAction::List, request, std::move(observer));
    }
    const auto completion_status = completed.wait_for(1s);
    const auto release_status = release_done.wait_for(1s);
    EXPECT_EQ(completion_status, std::future_status::ready);
    EXPECT_EQ(release_status, std::future_status::ready);
    // Join outside the callback even on assertion failure; no callback-owned gate is left blocked.
    if (completion_status == std::future_status::ready && release_status == std::future_status::ready) {
        EXPECT_EQ(completed.get().code, Code::Expired);
        ASSERT_TRUE(reentrant.valid());
        manager.tick_all(0);
        EXPECT_TRUE(reentrant.get().ok());
    }
    EXPECT_NO_THROW(host.provider.shutdown());
    EXPECT_FALSE(services.contains(IKernelControlService::kServiceId));
    ResourceScope scope({"ui_shell", {}});
    EXPECT_EQ(host.service->list().get().code, Code::Stopped);
}
TEST_F(KernelControlTest, ShutdownWaitsForCancelledObserverAndItsDestruction) {
    ResourceScope scope({"ui_shell", {}});
    auto gate = std::make_shared<LifecycleGate>();
    auto entered = gate->entered.get_future();
    std::promise<void> released;
    auto release_done = released.get_future();
    auto observer = std::make_shared<test::KernelControlObserver>();
    observer->on_started = [] { ADD_FAILURE() << "cancelled request started"; return false; };
    observer->on_completed = [&](KernelControlResult output) {
        EXPECT_EQ(output.code, Code::Cancelled);
        EXPECT_THROW(host.provider.shutdown(), std::logic_error);
        gate->block();
    };
    observer->on_released = [&] {
        EXPECT_THROW(host.provider.shutdown(), std::logic_error);
        released.set_value();
    };
    host.service->submit_observed(KernelControlAction::List, {}, std::move(observer));
    // Shutdown completing this second request proves it reached its wait while the first callback is blocked.
    auto queued = host.service->list();
    std::thread closing([&] {
        const auto entered_status = entered.wait_for(1s);
        EXPECT_EQ(entered_status, std::future_status::ready);
        if (entered_status != std::future_status::ready) {
            gate->release.set_value();
            return;
        }
        auto closed = std::async(std::launch::async, [&] { host.provider.shutdown(); });
        const auto queued_status = queued.wait_for(1s);
        EXPECT_EQ(queued_status, std::future_status::ready);
        if (queued_status == std::future_status::ready)
            EXPECT_EQ(queued.get().code, Code::Stopped);
        EXPECT_EQ(closed.wait_for(0ms), std::future_status::timeout);
        // Release unconditionally before checking/joining shutdown, including failed assertions.
        gate->release.set_value();
        closed.get();
        EXPECT_EQ(release_done.wait_for(0ms), std::future_status::ready);
    });
    manager.unload_all();
    closing.join();
    EXPECT_NO_THROW(host.provider.shutdown());
    EXPECT_FALSE(services.contains(IKernelControlService::kServiceId));
    EXPECT_EQ(host.service->list().get().code, Code::Stopped);
}

}
