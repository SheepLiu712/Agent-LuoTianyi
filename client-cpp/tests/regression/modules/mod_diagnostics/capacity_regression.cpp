// Linux standalone regression: compile with the kernel sources, curl and GTest.
#include <agentluo/contracts/device_health.hpp>
#include <agentluo/contracts/diagnostics.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <future>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#include <agentluo/kernel/module_manager.hpp>
#include "module.cpp"
#include <gtest/gtest.h>
#include <barrier>

namespace {
using namespace agentluo;
using namespace agentluo::diagnostics_detail;
class DiagnosticsCapacity : public ::testing::Test {
  protected:
    EventBus events_;
    ServiceRegistry services_;
    ModuleManager manager_{events_, services_};
    ModuleContext context_{events_, services_, agentluo::ModuleConfig{}, manager_.owner_dispatcher(), RuntimePaths{}};
    Diagnostics diagnostics_{context_, runtime_config(context_)};
};

// Deliberately untrusted provider for boundary/exception checks; integration uses the kernel provider.
class ControlProbe final : public IKernelControlService {
  public:
    KernelControlResult reply{KernelControlCode::Ok, "completed", {}};
    ResourceIdentity caller;
    KernelModuleRequest request;
    std::string unloaded;
    bool throws{};
    bool pending{};
    std::promise<void> entered;
    std::promise<KernelControlResult> completion;
    std::future<KernelControlResult> respond() {
        caller = current_resource_identity();
        if (throws)
            throw std::runtime_error("unlabelled-exception-secret token=token-secret password=password-secret");
        if (pending) {
            auto future = completion.get_future();
            entered.set_value();
            return future;
        }
        std::promise<KernelControlResult> done;
        done.set_value(reply);
        return done.get_future();
    }
    std::future<KernelControlResult> list(KernelControlOptions options) override {
        request.options = options;
        return respond();
    }
    std::future<KernelControlResult> load(KernelModuleRequest value) override {
        request = std::move(value);
        return respond();
    }
    std::future<KernelControlResult> unload(std::string id, KernelControlOptions) override {
        unloaded = std::move(id);
        return respond();
    }
    std::future<KernelControlResult> reload(KernelModuleRequest) override { return respond(); }
    std::future<KernelControlResult> swap_provider(std::string, KernelModuleRequest) override { return respond(); }
    std::future<KernelControlResult> unload_ui(KernelControlOptions) override { return respond(); }
    void submit_observed(KernelControlAction, KernelModuleRequest,
                         std::shared_ptr<IKernelControlObserver>, std::string) override {
        throw std::logic_error("diagnostics must use futures");
    }
};

TEST_F(DiagnosticsCapacity, MissingControlOnlyRejectsManagement) {
    for (const auto* line : {"/modules", "/load local_ux", "/unload local_ux"}) {
        const auto result = diagnostics_.execute_command(line).get();
        EXPECT_FALSE(result.ok);
        EXPECT_EQ(result.output, "module unavailable: kernel control");
    }
    EXPECT_TRUE(diagnostics_.execute_command("/help").get().ok);
    EXPECT_NO_THROW(diagnostics_.record_log("info", "test", "local log"));
    const auto manifest = DiagnosticsModule{}.manifest();
    const auto dependency = std::find_if(manifest.service_dependencies.begin(), manifest.service_dependencies.end(),
        [](const auto& value) { return value.service_id == IKernelControlService::kServiceId; });
    ASSERT_NE(dependency, manifest.service_dependencies.end());
    EXPECT_FALSE(dependency->required);
}

TEST_F(DiagnosticsCapacity, ControlResultsRetainFiveFieldsAndEnforceBudgets) {
    auto control = std::make_shared<ControlProbe>();
    services_.register_service<IKernelControlService>(control);
    KernelModuleMetadata module;
    module.id = "sample";
    module.state = "started";
    module.path = "sample.so";
    module.requires_mods = {"required"};
    module.optional_mods = {"optional"};
    module.status_detail = "token-secret password-secret config-secret";
    control->reply.modules.push_back(module);
    const auto listed = diagnostics_.execute_command("/modules").get();
    ASSERT_TRUE(listed.ok);
    ASSERT_EQ(listed.data.size(), 1u);
    EXPECT_EQ(listed.data[0], (Json{{"id", "sample"}, {"state", "started"}, {"path", "sample.so"},
                                   {"requires", {"required"}}, {"optional", {"optional"}}}));
    EXPECT_EQ(Json::parse(listed.output), listed.data);
    EXPECT_EQ(listed.output.find("secret"), std::string::npos);
    control->reply.modules[0].path.assign(300000, 'x');
    const auto rejected = diagnostics_.execute_command("/modules").get();
    EXPECT_FALSE(rejected.ok);
    EXPECT_NE(rejected.output.find("262144"), std::string::npos);
    control->reply.modules[0] = module;
    control->reply.modules[0].requires_mods.resize(1025, "dependency");
    EXPECT_FALSE(diagnostics_.execute_command("/modules").get().ok);
    control->reply = {KernelControlCode::QueueFull, R"({"token":"token-secret","password":"password-secret"})", {}};
    const auto failure = diagnostics_.execute_command("/load sample").get();
    EXPECT_FALSE(failure.ok);
    EXPECT_EQ(failure.output.find("token-secret"), std::string::npos);
    EXPECT_EQ(failure.output.find("password-secret"), std::string::npos);
    control->reply.detail.assign(5000, 'x');
    EXPECT_EQ(diagnostics_.execute_command("/modules").get().output, "diagnostics error exceeds 4096 bytes");
    control->throws = true;
    EXPECT_EQ(diagnostics_.execute_command("/modules").get().output, "module operation failed");
}

TEST_F(DiagnosticsCapacity, ControlRestoresCreationIdentityAndSendsOnlyId) {
    auto control = std::make_shared<ControlProbe>();
    services_.register_service<IKernelControlService>(control);
    std::unique_ptr<Diagnostics> owned;
    {
        ResourceScope creation({"diagnostics", {}});
        owned = std::make_unique<Diagnostics>(context_, runtime_config(context_));
    }
    {
        ResourceScope spoofed({"local_ipc", {}});
        const auto loaded = owned->execute_command("/load sample").get();
        ASSERT_TRUE(loaded.ok);
        EXPECT_EQ(loaded.data, (Json{{"id", "sample"}}));
        EXPECT_EQ(control->caller.owner, "diagnostics");
        EXPECT_EQ(control->request.id, "sample");
        EXPECT_FALSE(control->request.path);
        EXPECT_FALSE(control->request.config);
        const auto unloaded = owned->execute_command("/unload sample").get();
        EXPECT_TRUE(unloaded.ok);
        EXPECT_EQ(control->unloaded, "sample");
        EXPECT_EQ(control->caller.owner, "diagnostics");
    }
    owned->stop();
}

TEST_F(DiagnosticsCapacity, PendingControlStopsWithoutOwnerTickAndRetainedServiceIsInert) {
    auto control = std::make_shared<ControlProbe>();
    control->pending = true;
    auto entered = control->entered.get_future();
    services_.register_service<IKernelControlService>(control);
    auto pending = diagnostics_.execute_command("/modules");
    ASSERT_EQ(entered.wait_for(std::chrono::seconds(2)), std::future_status::ready);
    diagnostics_.stop();
    ASSERT_EQ(pending.wait_for(std::chrono::seconds(1)), std::future_status::ready);
    EXPECT_FALSE(pending.get().ok);
    EXPECT_THROW(diagnostics_.execute_command("/help"), std::runtime_error);
    EXPECT_THROW(diagnostics_.record_log("info", "test", "stopped"), std::runtime_error);
    control->completion.set_value({KernelControlCode::Cancelled, "owner queue request cancelled", {}});
}

TEST_F(DiagnosticsCapacity, CommandDeadlineBoundsPendingControlAndKeepsStopResponsive) {
    auto control = std::make_shared<ControlProbe>();
    control->pending = true;
    services_.register_service<IKernelControlService>(control);
    Diagnostics bounded(context_, {{"command_timeout_ms", 25}});
    auto entered = control->entered.get_future();
    const auto started = std::chrono::steady_clock::now();
    auto pending = bounded.execute_command("/modules");
    if (pending.wait_for(std::chrono::seconds(2)) != std::future_status::ready) {
        bounded.stop();
        FAIL() << "command did not time out";
    }
    auto result = pending.get();
    const auto elapsed = std::chrono::steady_clock::now() - started;
    ASSERT_EQ(entered.wait_for(std::chrono::seconds(0)), std::future_status::ready);
    EXPECT_FALSE(result.ok);
    EXPECT_EQ(result.output, "diagnostics command deadline exceeded");
    EXPECT_GE(elapsed, std::chrono::milliseconds(25));
    EXPECT_EQ(control->request.options.timeout, std::chrono::milliseconds(25));
    bounded.stop();
    control->completion.set_value({KernelControlCode::Cancelled, "cancelled", {}});
}

TEST_F(DiagnosticsCapacity, ScriptInputBytesAreBoundedBeforeExecution) {
    EXPECT_THROW(diagnostics_.run_script(std::vector<std::string>(1025, "/help")).get(), std::length_error);
    EXPECT_THROW(diagnostics_.run_script({std::string(65537, 'x')}).get(), std::length_error);
    EXPECT_THROW(diagnostics_.run_script(std::vector<std::string>(17, std::string(65536, 'x'))).get(),
                 std::length_error);
}

TEST_F(DiagnosticsCapacity, SingleInputCapturesAreBounded) {
    EXPECT_THROW(diagnostics_.execute_command(std::string(65537, 'x')).get(), std::length_error);
    EXPECT_THROW(diagnostics_.probe_connectivity(std::string(8193, 'x'), 1).get(), std::length_error);
    EXPECT_THROW(diagnostics_.export_redacted_logs(std::string(4097, 'x')).get(), std::length_error);
    const auto oversized_probe = diagnostics_.execute_command("/probe " + std::string(8193, 'x')).get();
    EXPECT_FALSE(oversized_probe.ok);
    EXPECT_NE(oversized_probe.output.find("8192"), std::string::npos);
}

TEST_F(DiagnosticsCapacity, ExactInputBoundariesAndReservedCapacity) {
    EXPECT_TRUE(diagnostics_.execute_command("/help" + std::string(65536 - 5, ' ')).get().ok);
    EXPECT_EQ(diagnostics_.run_script(std::vector<std::string>(1024, "/help")).get().size(), 1024u);
    EXPECT_EQ(diagnostics_.run_script(std::vector<std::string>(16, std::string(65536, 'x'))).get().size(), 16u);
    std::string short_line = "/help";
    short_line.reserve(capacity::kScriptRetainedBytes + 1);
    EXPECT_THROW(diagnostics_.execute_command(std::move(short_line)).get(), std::length_error);
    std::vector<std::string> lines{"/help"};
    lines.reserve(capacity::kScriptRetainedBytes / sizeof(std::string) + 1);
    EXPECT_THROW(diagnostics_.run_script(std::move(lines)).get(), std::length_error);
}

class LargeHealth final : public IDeviceHealthService {
  public:
    std::size_t size = 80000;
    std::atomic<int> calls{};
    DeviceHealthSnapshot snapshot() override { return {}; }
    Json budget_config() const override { return Json::object(); }
    Json snapshot_json() override { ++calls; return std::string(size, 'x'); }
};

TEST_F(DiagnosticsCapacity, AccumulatedOutputAndJsonStopScriptAndExposeError) {
    auto health = std::make_shared<LargeHealth>();
    services_.register_service<IDeviceHealthService>(health);
    auto small = diagnostics_.run_script(std::vector<std::string>(6, "/health")).get();
    ASSERT_EQ(small.size(), 6u);
    for (const auto& result : small) {
        ASSERT_TRUE(result.ok);
        EXPECT_EQ(Json::parse(result.output), result.data);
    }
    health->calls = 0;
    try {
        diagnostics_.run_script(std::vector<std::string>(20, "/health")).get();
        FAIL() << "unbounded accumulated script results";
    } catch (const std::length_error& error) {
        EXPECT_NE(std::string(error.what()).find("1048576"), std::string::npos);
        EXPECT_NE(std::string(error.what()).find("stopped after 7 commands"), std::string::npos);
    }
    EXPECT_EQ(health->calls.load(), 7); // Commands after the rejected result must not run.
    EXPECT_TRUE(diagnostics_.execute_command("/help").get().ok);
    health->size = 300000;
    const auto rejected = diagnostics_.execute_command("/health").get();
    EXPECT_FALSE(rejected.ok);
    EXPECT_NE(rejected.output.find("262144"), std::string::npos);
}

TEST(DiagnosticsResultCapacity, CountsOutputAndJsonCapacityAndBoundsEscaping) {
    using namespace capacity;
    CommandResult result{true, "x", "x"};
    result.output.reserve(kCommandResultBytes + 1);
    EXPECT_THROW(result_bytes(result), std::length_error);
    result = {true, "x", "x"};
    result.data.get_ref<std::string&>().reserve(kCommandResultBytes + 1);
    EXPECT_THROW(result_bytes(result), std::length_error);
    Json array = Json::array();
    array.get_ref<Json::array_t&>().reserve(kCommandResultBytes / sizeof(Json) + 1);
    EXPECT_THROW(from_json(true, std::move(array)), std::length_error);
    EXPECT_THROW(from_json(true, std::string(60000, '\0')), std::length_error);
    const auto ordinary = from_json(true, Json{{"note", "quoted\"\n中文"}});
    EXPECT_EQ(Json::parse(ordinary.output), ordinary.data);
}

TEST(DiagnosticsExecutorCapacity, ConcurrentBudgetIncludesRunningInputAndReservedResults) {
    capacity::Executor executor;
    std::promise<void> entered, release;
    auto released = release.get_future().share();
    auto first = executor.submit([&] { entered.set_value(); released.wait(); }, 0,
                                 capacity::kScriptResultBytes);
    if (entered.get_future().wait_for(std::chrono::seconds(5)) != std::future_status::ready) {
        release.set_value();
        FAIL() << "worker did not start";
    }
    std::barrier start(7);
    std::vector<std::future<void>> futures(6);
    std::vector<std::thread> callers;
    std::atomic<int> rejected{};
    for (std::size_t index = 0; index != futures.size(); ++index)
        callers.emplace_back([&, index] {
            start.arrive_and_wait();
            try { futures[index] = executor.submit([] {}, 0, capacity::kScriptResultBytes); }
            catch (const std::length_error&) { ++rejected; }
        });
    start.arrive_and_wait();
    for (auto& thread : callers)
        thread.join();
    EXPECT_EQ(rejected.load(), 5); // Two 1 MiB results plus working reservations fit in 4 MiB.
    release.set_value();
    first.wait();
    for (auto& future : futures)
        if (future.valid())
            future.wait();
    EXPECT_EQ(executor.retained_bytes(), 0u);
    EXPECT_NO_THROW(executor.submit([] {}, 0, capacity::kScriptResultBytes).get());
    auto failed = executor.submit([] { throw std::runtime_error("operation failed"); }, 0,
                                  capacity::kScriptResultBytes);
    EXPECT_THROW(failed.get(), std::runtime_error);
    EXPECT_EQ(executor.retained_bytes(), 0u);
    EXPECT_NO_THROW(executor.submit([] {}, 0, capacity::kScriptResultBytes).get());
    executor.stop();
    EXPECT_THROW(executor.submit([] {}, 0), std::runtime_error);
    EXPECT_EQ(executor.retained_bytes(), 0u);
}
} // namespace
