#include <agentluo/support/module_config.hpp>
#include <agentluo/contracts/ui_action.hpp>
#include <agentluo/contracts/ui_shell.hpp>
#include <agentluo/contracts/ui_layout.hpp>
#include <agentluo/contracts/ui_plugin.hpp>
#include <agentluo/contracts/abi.hpp>
#include <gtest/gtest.h>
#include <agentluo/kernel/module_manager.hpp>
#include <agentluo/kernel/resource_scope.hpp>
#include <agentluo/kernel/kernel_events.hpp>
#include <agentluo/contracts/sync.hpp>
#include "kernel_control_fixture.hpp"
#include <dlfcn.h>
#include <chrono>
#include <filesystem>
#include <algorithm>

// Compile the actual callbacks into this test without exporting module entry points.
// The separate production DSO below is still loaded by ModuleManager, never linked.
#undef AGENTLUO_EXPORT_MODULE
#define AGENTLUO_EXPORT_MODULE(ClassName)
#include "../../modules/mod_debug_panel/module.cpp"
#undef AGENTLUO_EXPORT_MODULE

namespace {
using namespace agentluo;
using namespace std::chrono_literals;
constexpr const char* kPanelPlugin = "builtin.kernel_mgr";
constexpr std::size_t kMaxDiagnosticSchemaBytes = 32768;
struct CapturedPlugin {
    ResourceIdentity identity;
    UiPluginDescriptor descriptor;
};
class CapturingShell final : public IUiShellService {
  public:
    std::shared_ptr<IUiShellService> delegate;
    std::shared_ptr<CapturedPlugin> captured;
    UiLayoutConfig layout;
    unsigned layout_updates{};
    bool visible{};
    void register_plugin(UiPluginDescriptor descriptor) override {
        EXPECT_EQ(descriptor.plugin_id, kPanelPlugin);
        EXPECT_FALSE(captured);
        captured = std::make_shared<CapturedPlugin>(CapturedPlugin{current_resource_identity(), descriptor});
        visible = descriptor.default_visible;
        if (delegate)
            delegate->register_plugin(std::move(descriptor));
    }
    void unregister_plugin(const std::string& id) override {
        if (delegate)
            delegate->unregister_plugin(id);
        captured.reset();
    }
    bool load_declarative_plugin_file(const std::string&) override { return false; }
    bool load_declarative_plugin_json(const Json&) override { return false; }
    void set_plugin_visible(const std::string& id, bool value) override {
        visible = value;
        if (delegate)
            delegate->set_plugin_visible(id, value);
    }
    bool is_plugin_visible(const std::string& id) const override {
        return delegate ? delegate->is_plugin_visible(id) : visible;
    }
    void set_plugin_order(const std::string& id, int value) override {
        if (delegate)
            delegate->set_plugin_order(id, value);
    }
    void set_plugin_slot(const std::string& id, UiSlot slot) override {
        if (delegate)
            delegate->set_plugin_slot(id, slot);
    }
    void apply_layout_config(const Json& patch) override {
        patch.at("layout").get_to(layout);
        ++layout_updates;
        if (delegate)
            delegate->apply_layout_config(patch);
    }
    Json export_layout_config() const override {
        return delegate ? delegate->export_layout_config() : Json{{"layout", Json(layout)}};
    }
    void save_layout_config() override {}
    void apply_layout_preset(const std::string&) override {}
    void set_theme(const std::string&) override {}
    std::string current_theme() const override { return "light_tianyi"; }
    void open_drawer(const std::string&) override {}
    void close_drawer() override {}
    std::string active_drawer() const override { return {}; }
    Json list_plugins() const override { return delegate ? delegate->list_plugins() : Json::array(); }
};
class ManifestOnlyModule final : public IModule {
    ModuleManifest manifest_;
  public:
    explicit ManifestOnlyModule(ModuleManifest manifest) : manifest_(std::move(manifest)) {}
    ModuleManifest manifest() const override { return manifest_; }
    void init(ModuleContext&) override {}
    void start() override {}
    void stop() override {}
    void shutdown() override {}
};
void register_probe(ModuleManager& manager, const std::string& id, const std::string& required = {},
                    bool sync_provider = false) {
    ModuleManifest manifest{id};
    if (!required.empty())
        manifest.requires_mods = {required};
    if (sync_provider)
        manifest.provides_services = {{ISyncService::kServiceId, 1}};
    manager.register_factory(id, [manifest] { return new ManifestOnlyModule(manifest); });
}
bool has_module(ModuleManager& manager, const std::string& id) {
    const auto modules = manager.list_modules();
    return std::any_of(modules.begin(), modules.end(), [&](const auto& item) { return item.manifest.id == id; });
}
bool schema_has(const Json& value, const std::string& key, const Json& expected) {
    if (value.is_object() && value.contains(key) && value.at(key) == expected)
        return true;
    if (value.is_structured())
        for (const auto& child : value)
            if (schema_has(child, key, expected))
                return true;
    return false;
}
void expect_panel_unmapped() {
    const auto path = (std::filesystem::path(AGENTLUO_TEST_MODULE_DIR) / "libmod_debug_panel.so").string();
    auto* mapped = dlopen(path.c_str(), RTLD_NOW | RTLD_NOLOAD);
    EXPECT_EQ(mapped, nullptr);
    if (mapped)
        dlclose(mapped);
}
class PanelCallbacks : public testing::Test {
  protected:
    EventBus events;
    ServiceRegistry services;
    ModuleManager manager{events, services, AGENTLUO_TEST_MODULE_DIR, agentluo::validate_contracts_abi};
    std::unique_ptr<test::KernelControlFixture> host;
    std::shared_ptr<CapturingShell> shell = std::make_shared<CapturingShell>();
    std::unique_ptr<ModuleContext> context;
    DebugPanelModule panel;
    void start(bool with_control) {
        if (with_control)
            host = std::make_unique<test::KernelControlFixture>(manager, services);
        ResourceScope ui({"ui_shell", {}});
        services.register_service<IUiShellService>(shell);
        ResourceScope owner({"debug_panel", {}});
        context = std::make_unique<ModuleContext>(events, services, agentluo::ModuleConfig{}, manager.owner_dispatcher(),
                                                  RuntimePaths{});
        const auto dependencies = panel.manifest().service_dependencies;
        ASSERT_EQ(dependencies.size(), 2u);
        EXPECT_EQ(dependencies[0].service_id, IUiShellService::kServiceId);
        EXPECT_EQ(dependencies[1].service_id, IKernelControlService::kServiceId);
        panel.init(*context);
        panel.start();
        ASSERT_TRUE(shell->captured);
        EXPECT_EQ(shell->captured->identity.owner, "debug_panel");
        EXPECT_FALSE(shell->visible);
    }
    void action(const std::string& name, Json payload = Json::object()) {
        // Enter from an unrelated caller: the actual panel callback must bind its own identity.
        ResourceScope caller({"untrusted_test_caller", {}});
        shell->captured->descriptor.on_action(name, payload);
    }
    Json schema() { return shell->captured->descriptor.schema_provider(); }
    void TearDown() override {
        panel.shutdown();
        manager.unload_all();
        host.reset();
        services.remove_owner("ui_shell");
    }
};
TEST_F(PanelCallbacks, MissingHostKeepsRealPanelUsableAndReportsUnavailable) {
    start(false);
    EXPECT_TRUE(schema_has(schema(), "id", "maint_on"));
    action("module.load", {{"id", "probe"}});
    EXPECT_TRUE(manager.list_modules().empty());
    action("ui.maint", {{"value", true}});
    EXPECT_TRUE(schema_has(schema(), "id", "maint_off"));
    action("module.load", {{"id", "probe"}});
    const auto diagnostic = schema();
    EXPECT_TRUE(schema_has(diagnostic, "text", "host control unavailable"));
    EXPECT_LT(diagnostic.dump().size(), kMaxDiagnosticSchemaBytes);
    EXPECT_TRUE(services.find<IUiShellService>());
    EXPECT_TRUE(manager.list_modules().empty());
    action("settings.layout_field", {{"key", "stage_scale"}, {"value", 1.2}});
    EXPECT_DOUBLE_EQ(shell->layout.stage_scale, 1.2);
}
TEST_F(PanelCallbacks, LockAndValidatedPartialLayoutUseActualCallbacks) {
    start(true);
    register_probe(manager, "probe");
    action("module.load", {{"id", "probe"}});
    manager.tick_all(0);
    EXPECT_TRUE(host->provider.audit().empty());
    EXPECT_FALSE(has_module(manager, "probe"));
    action("settings.layout_field", {{"key", "stage_scale"}, {"value", 1.2}});
    EXPECT_EQ(shell->layout_updates, 0u);
    action("ui.maint", {{"value", "not-a-bool"}});
    EXPECT_TRUE(schema_has(schema(), "id", "maint_on"));
    action("ui.maint", {{"value", true}});
    const auto original = shell->layout;
    action("settings.layout_field", {{"key", "stage_scale"}, {"value", 1.2}});
    EXPECT_EQ(shell->layout_updates, 1u);
    EXPECT_DOUBLE_EQ(shell->layout.stage_scale, 1.2);
    EXPECT_EQ(shell->layout.dock_position, original.dock_position);
    EXPECT_EQ(shell->layout.drawer_side, original.drawer_side);
    action("ui.set_layout", {{"layout", {{"stage_scale", 1.3}, {"drawer_side", "invalid"}}}});
    EXPECT_EQ(shell->layout_updates, 1u);
    EXPECT_DOUBLE_EQ(shell->layout.stage_scale, 1.2);
    action("ui.maint", {{"value", false}});
    action("module.load", {{"id", "probe"}});
    manager.tick_all(0);
    EXPECT_TRUE(host->provider.audit().empty());
}
TEST_F(PanelCallbacks, ObservedControlUsesPanelOwnerAndFixedCompletionDetail) {
    start(true);
    register_probe(manager, "probe");
    action("ui.maint", {{"value", true}});
    action("settings.layout_field", {{"key", "stage_scale"}, {"value", "invalid"}});
    EXPECT_TRUE(schema_has(schema(), "text", "invalid module request"));
    action("module.load", {{"id", "probe"}});
    EXPECT_FALSE(has_module(manager, "probe"));
    manager.tick_all(0);
    EXPECT_TRUE(has_module(manager, "probe"));
    ASSERT_EQ(host->provider.audit().size(), 1u);
    EXPECT_EQ(host->provider.audit().back().subject, "debug_panel");
    EXPECT_EQ(host->provider.audit().back().code, KernelControlCode::Ok);
    EXPECT_TRUE(schema_has(schema(), "text", ""));
    action("module.unload", {{"id", "missing"}});
    manager.tick_all(0);
    EXPECT_TRUE(schema_has(schema(), "text", "module is not loaded"));
    const auto before = host->provider.audit().size();
    action("module.reload", {{"id", "debug_panel"}});
    action("module.unload", {{"id", "debug_panel"}});
    manager.tick_all(0);
    EXPECT_EQ(host->provider.audit().size(), before);
    auto retained = shell->captured;
    panel.stop();
    EXPECT_FALSE(shell->captured);
    EXPECT_TRUE(retained->descriptor.schema_provider().empty());
    retained->descriptor.on_action("module.load", {{"id", "missing"}});
    manager.tick_all(0);
    EXPECT_EQ(host->provider.audit().size(), before);
}
TEST_F(PanelCallbacks, StopRejectsQueuedObservedActionAndRetainedCallbacksAreInert) {
    start(true);
    register_probe(manager, "probe");
    action("ui.maint", {{"value", true}});
    auto previous = shell->captured;
    action("module.load", {{"id", "probe"}});
    panel.stop();
    manager.tick_all(0);
    EXPECT_FALSE(has_module(manager, "probe"));
    ASSERT_EQ(host->provider.audit().size(), 1u);
    EXPECT_EQ(host->provider.audit().back().subject, "debug_panel");
    EXPECT_EQ(host->provider.audit().back().code, KernelControlCode::Denied);
    EXPECT_TRUE(previous->descriptor.schema_provider().empty());
    previous->descriptor.on_action("module.load", {{"id", "probe"}});
    manager.tick_all(0);
    EXPECT_EQ(host->provider.audit().size(), 1u);
}
TEST_F(PanelCallbacks, ProductionPolicyRejectsPanelSelfUnloadAndReload) {
    start(true);
    ResourceScope owner({"debug_panel", {}});
    auto unload = host->service->unload("debug_panel");
    auto reload = host->service->reload({"debug_panel"});
    EXPECT_EQ(unload.wait_for(0ms), std::future_status::ready);
    EXPECT_EQ(reload.wait_for(0ms), std::future_status::ready);
    EXPECT_EQ(unload.get().code, KernelControlCode::Denied);
    EXPECT_EQ(reload.get().code, KernelControlCode::Denied);
    EXPECT_EQ(host->provider.audit().size(), 2u);
}
class PanelIntegration : public testing::Test {
  protected:
    EventBus events;
    ServiceRegistry services;
    ModuleManager manager{events, services, AGENTLUO_TEST_MODULE_DIR, agentluo::validate_contracts_abi};
    std::unique_ptr<test::KernelControlFixture> host;
    std::shared_ptr<CapturingShell> shell;
    std::vector<std::string> lifecycle;
    EventBus::Subscription subscription;
    void start(bool with_control = true) {
        if (with_control)
            host = std::make_unique<test::KernelControlFixture>(manager, services);
        ResourceScope owner({"test_host", {}});
        subscription = events.subscribe<ModuleLifecycleEvent>([this](const auto& event) {
            lifecycle.push_back(event.module_id + ":" + event.state);
            if (event.module_id != "ui_shell" || event.state != "started")
                return;
            auto proxy = std::make_shared<CapturingShell>();
            proxy->delegate = services.find<IUiShellService>();
            ResourceScope ui({"ui_shell", {}});
            services.unregister_service<IUiShellService>();
            services.register_service<IUiShellService>(proxy);
            shell = std::move(proxy);
        });
        ASSERT_TRUE(manager.load_module({"display_sdl2", {}, agentluo::encode_module_config({{"headless_test", true}})}));
        ASSERT_TRUE(manager.load_module({"ui_shell"})) << manager.last_error();
        ASSERT_TRUE(shell);
    }
    void load_panel() {
        ASSERT_TRUE(manager.load_module({"debug_panel"})) << manager.last_error();
        ASSERT_TRUE(shell->captured);
        EXPECT_EQ(shell->captured->identity.owner, "debug_panel");
        EXPECT_TRUE(shell->captured->identity.library);
    }
    KernelControlResult unload_ui() {
        std::future<KernelControlResult> output;
        {
            ResourceScope owner({"ui_shell", {}});
            output = host->service->unload_ui();
        }
        manager.tick_all(0);
        if (output.wait_for(0ms) != std::future_status::ready) {
            ADD_FAILURE() << "UnloadUi did not finish in its owner batch";
            host->provider.shutdown();
        }
        return output.get();
    }
    void TearDown() override {
        manager.unload_all();
        EXPECT_TRUE(manager.list_modules().empty());
        host.reset();
        shell.reset();
        subscription.reset();
        manager.tick_all(0);
    }
};
TEST_F(PanelIntegration, ProductionPanelStartsWithoutControlProvider) {
    start(false);
    load_panel();
    EXPECT_FALSE(shell->is_plugin_visible(kPanelPlugin));
    const auto descriptor = shell->captured;
    EXPECT_TRUE(schema_has(descriptor->descriptor.schema_provider(), "id", "maint_on"));
    descriptor->descriptor.on_action("ui.maint", {{"value", true}});
    descriptor->descriptor.on_action("module.load", {{"id", "missing"}});
    EXPECT_TRUE(schema_has(descriptor->descriptor.schema_provider(), "text", "host control unavailable"));
    EXPECT_TRUE(services.find<IUiActionService>());
    EXPECT_TRUE(services.find<IUiShellService>());
    EXPECT_FALSE(has_module(manager, "missing"));
    descriptor->descriptor.on_action("settings.layout_field", {{"key", "stage_scale"}, {"value", 1.2}});
    EXPECT_DOUBLE_EQ(shell->export_layout_config().at("layout").at("stage_scale").get<double>(), 1.2);
}
TEST_F(PanelIntegration, RequiredPanelConsumerPreventsEntireUiCascade) {
    start();
    load_panel();
    register_probe(manager, "panel_blocker", "debug_panel");
    ASSERT_TRUE(manager.load_module({"panel_blocker"}));
    lifecycle.clear();
    const auto output = unload_ui();
    EXPECT_EQ(output.code, KernelControlCode::DependencyRequired);
    EXPECT_EQ(output.detail, "module has required consumers");
    EXPECT_TRUE(has_module(manager, "debug_panel"));
    EXPECT_TRUE(has_module(manager, "ui_shell"));
    EXPECT_TRUE(services.find<IUiShellService>());
    EXPECT_TRUE(shell->captured);
    EXPECT_EQ(std::count(lifecycle.begin(), lifecycle.end(), "debug_panel:stopped"), 0);
    EXPECT_EQ(std::count(lifecycle.begin(), lifecycle.end(), "ui_shell:stopped"), 0);
    ASSERT_TRUE(manager.unload_module("panel_blocker"));
    EXPECT_TRUE(unload_ui().ok());
    EXPECT_FALSE(has_module(manager, "debug_panel"));
    EXPECT_FALSE(has_module(manager, "ui_shell"));
}
TEST_F(PanelIntegration, RequiredShellConsumerReportsPartialUninstallAndCanRecover) {
    start();
    load_panel();
    register_probe(manager, "shell_blocker", "ui_shell");
    ASSERT_TRUE(manager.load_module({"shell_blocker"}));
    lifecycle.clear();
    const auto output = unload_ui();
    EXPECT_EQ(output.code, KernelControlCode::OperationFailed);
    EXPECT_EQ(output.detail, "debug panel unloaded; UI shell remains loaded");
    EXPECT_FALSE(has_module(manager, "debug_panel"));
    EXPECT_TRUE(has_module(manager, "ui_shell"));
    EXPECT_TRUE(services.find<IUiShellService>());
    EXPECT_FALSE(shell->captured);
    EXPECT_EQ(std::count(lifecycle.begin(), lifecycle.end(), "debug_panel:stopped"), 1);
    EXPECT_EQ(std::count(lifecycle.begin(), lifecycle.end(), "ui_shell:stopped"), 0);
    ASSERT_TRUE(manager.unload_module("shell_blocker"));
    EXPECT_TRUE(unload_ui().ok());
    EXPECT_FALSE(has_module(manager, "ui_shell"));
}
class PanelRestart : public PanelIntegration, public testing::WithParamInterface<bool> {};
TEST_P(PanelRestart, ObservedProviderRestartHandsOffBeforePanelStopAndCancelsOldRequests) {
    start();
    register_probe(manager, "panel_provider_a", {}, true);
    register_probe(manager, "panel_provider_b", {}, true);
    ASSERT_TRUE(manager.load_module({"panel_provider_a"}));
    load_panel();
    auto previous_shell = shell;
    auto previous = shell->captured;
    previous->descriptor.on_action("ui.maint", {{"value", true}});
    EXPECT_TRUE(schema_has(previous->descriptor.schema_provider(), "id", "maint_off"));
    const bool swap = GetParam();
    std::promise<KernelControlResult> completion;
    auto completed = completion.get_future();
    bool started = false, released = false;
    auto observer = std::make_shared<test::KernelControlObserver>();
    const std::weak_ptr<void> library = previous->identity.library;
    lifecycle.clear();
    observer->on_started = [&] {
        EXPECT_FALSE(library.expired());
        EXPECT_TRUE(previous_shell->captured);
        EXPECT_EQ(std::count(lifecycle.begin(), lifecycle.end(), "debug_panel:stopped"), 0);
        EXPECT_EQ(current_resource_identity().owner, "debug_panel");
        started = true;
        return true;
    };
    observer->on_completed = [&](KernelControlResult result) {
        EXPECT_TRUE(started);
        EXPECT_FALSE(library.expired());
        EXPECT_EQ(current_resource_identity().owner, "debug_panel");
        EXPECT_EQ(std::count(lifecycle.begin(), lifecycle.end(), "debug_panel:stopped"), 1);
        completion.set_value(std::move(result));
    };
    observer->on_released = [&] {
        EXPECT_FALSE(library.expired());
        released = true;
    };
    std::future<KernelControlResult> stale;
    {
        ResourceScope caller(previous->identity);
        auto ordinary = swap ? host->service->swap_provider("panel_provider_a", {"panel_provider_b"})
                             : host->service->reload({"panel_provider_a"});
        manager.tick_all(0);
        ASSERT_EQ(ordinary.wait_for(0ms), std::future_status::ready);
        EXPECT_EQ(ordinary.get().code, KernelControlCode::Denied);
        host->service->submit_observed(swap ? KernelControlAction::SwapProvider : KernelControlAction::Reload,
                                      {swap ? "panel_provider_b" : "panel_provider_a"}, observer,
                                      swap ? "panel_provider_a" : "");
        stale = host->service->list();
    }
    observer.reset();
    manager.tick_all(0);
    ASSERT_EQ(completed.wait_for(0ms), std::future_status::ready);
    const auto result = completed.get();
    EXPECT_TRUE(result.ok()) << result.detail;
    EXPECT_EQ(result.detail, "completed");
    EXPECT_TRUE(released);
    EXPECT_EQ(std::count(lifecycle.begin(), lifecycle.end(), "ui_shell:stopped"), 1);
    EXPECT_EQ(std::count(lifecycle.begin(), lifecycle.end(), "debug_panel:started"), 1);
    ASSERT_EQ(stale.wait_for(0ms), std::future_status::ready);
    EXPECT_EQ(stale.get().code, KernelControlCode::Cancelled);
    ASSERT_TRUE(shell->captured);
    EXPECT_NE(shell.get(), previous_shell.get());
    EXPECT_TRUE(previous->descriptor.schema_provider().empty());
    const auto audit_count = host->provider.audit().size();
    previous->descriptor.on_action("module.unload", {{"id", "panel_provider_b"}});
    EXPECT_EQ(host->provider.audit().size(), audit_count);
    EXPECT_TRUE(has_module(manager, swap ? "panel_provider_b" : "panel_provider_a"));
    EXPECT_TRUE(schema_has(shell->captured->descriptor.schema_provider(), "id", "maint_on"));
    shell->captured->descriptor.on_action("ui.maint", {{"value", true}});
    EXPECT_TRUE(schema_has(shell->captured->descriptor.schema_provider(), "id", "maint_off"));
    shell->captured->descriptor.on_action("ui.maint", {{"value", false}});
    EXPECT_FALSE(shell->is_plugin_visible(kPanelPlugin));
    const auto plugins = shell->list_plugins();
    EXPECT_EQ(std::count_if(plugins.begin(), plugins.end(), [](const auto& item) {
        return item.at("plugin_id") == kPanelPlugin;
    }), 1);
    manager.unload_all();
    // A retained native descriptor keeps the retired DSO alive until its callbacks are destroyed.
    EXPECT_FALSE(library.expired());
    previous.reset();
    previous_shell.reset();
    shell.reset();
    manager.tick_all(0);
    EXPECT_TRUE(library.expired());
    expect_panel_unmapped();
}
INSTANTIATE_TEST_SUITE_P(ReloadAndSwap, PanelRestart, testing::Values(false, true));
TEST(DebugPanel, HotUnloadPreservesShellAndUiUnloadCascades) {
    EventBus events;
    ServiceRegistry services;
    ModuleManager manager(events, services, AGENTLUO_TEST_MODULE_DIR, agentluo::validate_contracts_abi);
    test::KernelControlFixture host(manager, services);
    ASSERT_TRUE(manager.load_module({"display_sdl2", {}, agentluo::encode_module_config({{"headless_test", true}})}));
    ASSERT_TRUE(manager.load_module({"ui_shell"}));
    auto shell = services.find<IUiShellService>();
    ASSERT_TRUE(shell);
    const auto builtin_count = shell->list_plugins().size();
    for (int iteration = 0; iteration < 3; ++iteration) {
        ASSERT_TRUE(manager.load_module({"debug_panel"})) << manager.last_error();
        EXPECT_EQ(shell->list_plugins().size(), builtin_count + 1);
        EXPECT_FALSE(shell->is_plugin_visible("builtin.kernel_mgr"));
        ASSERT_TRUE(manager.unload_module("debug_panel")) << manager.last_error();
        EXPECT_EQ(shell->list_plugins().size(), builtin_count);
        EXPECT_TRUE(services.find<IUiShellService>());
        manager.tick_all(0);
        const auto path = (std::filesystem::path(AGENTLUO_TEST_MODULE_DIR) / "libmod_debug_panel.so").string();
        auto* mapped = dlopen(path.c_str(), RTLD_NOW | RTLD_NOLOAD);
        EXPECT_EQ(mapped, nullptr);
        if (mapped)
            dlclose(mapped);
    }
    ASSERT_TRUE(manager.load_module({"debug_panel"}));
    EXPECT_FALSE(manager.unload_module("ui_shell"));
    std::future<KernelControlResult> result;
    {
        ResourceScope identity({"ui_shell", {}});
        result = host.service->unload_ui();
    }
    manager.tick_all(0);
    ASSERT_EQ(result.wait_for(0ms), std::future_status::ready);
    EXPECT_TRUE(result.get().ok());
    EXPECT_FALSE(services.find<IUiShellService>());
    EXPECT_TRUE(shell->list_plugins().empty());
    shell.reset();
    manager.unload_all();
}
}
