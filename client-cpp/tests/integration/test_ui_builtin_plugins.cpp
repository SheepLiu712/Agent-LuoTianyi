/**
 * 依赖调试界面模块与内置插件注册器，验证服务生命周期、动作和插件快照契约。
 */
#include <agentluo/support/module_config.hpp>
#include <agentluo/contracts/ui_action.hpp>
#include <agentluo/contracts/ui_shell.hpp>
#include <agentluo/contracts/ui_plugin.hpp>
#include <agentluo/contracts/device_health.hpp>
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/system.hpp>
#include <agentluo/contracts/json.hpp>
#include <future>
#include <stdexcept>
#include <string>
#include <utility>
#include <agentluo/kernel/module_manager.hpp>
#include "kernel_control_fixture.hpp"
#include <chrono>
#include <dlfcn.h>
#include <filesystem>
#include <fstream>
#include <gtest/gtest.h>
#include <thread>

namespace {
using namespace agentluo;
using namespace std::chrono_literals;
struct Health final : IDeviceHealthService {
    DeviceHealthSnapshot snapshot() override {
        DeviceHealthSnapshot h;
        h.has_temp = true;
        h.soc_temp_celsius = 54;
        h.mem_total_kib = 2048;
        h.mem_available_kib = 1024;
        return h;
    }
    Json snapshot_json() override {
        return snapshot();
    }
    Json budget_config() const override {
        return Json::object();
    }
};
class HealthModule final : public IModule {
    ModuleContext* ctx_{};

  public:
    ModuleManifest manifest() const override {
        ModuleManifest m{"ui_health_probe"};
        m.provides_services = {{IDeviceHealthService::kServiceId, 1}};
        return m;
    }
    void init(ModuleContext& c) override {
        ctx_ = &c;
    }
    void start() override {
        ctx_->services().register_service<IDeviceHealthService>(std::make_shared<Health>());
    }
    void stop() override {
        ctx_->services().unregister_service<IDeviceHealthService>();
    }
    void shutdown() override {
        ctx_ = nullptr;
    }
};
class UiBuiltinIntegration : public ::testing::Test {
  protected:
    std::filesystem::path root;
    EventBus events;
    ServiceRegistry services;
    ModuleManager manager{events, services, AGENTLUO_TEST_MODULE_DIR, agentluo::validate_contracts_abi};
    test::KernelControlFixture control_host{manager, services};
    std::shared_ptr<IUiShellService> shell;
    std::shared_ptr<IUiActionService> gui;
    void SetUp() override {
        root = std::filesystem::temp_directory_path() /
               ("agentluo-builtin-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
        ASSERT_TRUE(std::filesystem::create_directory(root));
        std::filesystem::create_directories(root / "config/ui_plugins");
        for (const auto* name : {"ui_themes.json", "ui_layout.json"})
            std::filesystem::copy_file(std::filesystem::path(AGENTLUO_UI_TEST_CONFIG_DIR) / name,
                                       root / "config" / name);
        std::filesystem::copy_file(std::filesystem::path(AGENTLUO_UI_TEST_EXAMPLES_DIR) /
                                       "ui_plugins/example_pomodoro.json",
                                   root / "config/ui_plugins/pomodoro.json");
        RuntimePaths paths;
        paths.config_dir = (root / "config").string();
        paths.data_dir = (root / "data").string();
        manager.set_runtime_paths(paths);
        ASSERT_TRUE(manager.load_module({"display_sdl2", {}, agentluo::encode_module_config({{"headless_test", true}})})) << manager.last_error();
        ASSERT_TRUE(manager.load_module({"ui_shell"})) << manager.last_error();
#if AGENTLUO_TEST_PANEL_ENABLED
        ASSERT_TRUE(manager.load_module({"debug_panel"})) << manager.last_error();
#endif
        gui = services.find<IUiActionService>();
        shell = services.find<IUiShellService>();
        ASSERT_TRUE(gui);
        ASSERT_TRUE(shell);
    }
    void TearDown() override {
        manager.unload_all();
        gui.reset();
        shell.reset();
        manager.tick_all(0);
        // 此目录由夹具创建；不使用计算得出的外部路径。
        std::error_code ec;
        if (!root.empty())
            std::filesystem::remove_all(root, ec);
    }
    Json action(std::string name, Json args = Json::object()) {
        auto f = gui->submit(std::move(name), std::move(args));
        const auto deadline = std::chrono::steady_clock::now() + 2s;
        while (f.wait_for(0ms) != std::future_status::ready && std::chrono::steady_clock::now() < deadline) {
            manager.tick_all(1.0 / 60);
            std::this_thread::yield();
        }
        if (f.wait_for(0ms) != std::future_status::ready)
            throw std::runtime_error("UI action timeout");
        return f.get();
    }
    Json status(const std::string& id) {
        for (const auto& p : shell->list_plugins())
            if (p["plugin_id"] == id)
                return p;
        throw std::runtime_error("missing plugin: " + id);
    }
};
TEST_F(UiBuiltinIntegration, RegistersBothServicesAndAllBuiltinsAutomatically) {
    const auto list = action("ui.list_plugins");
    for (const auto* id : {"builtin.hud.clock",
                           "builtin.hud.sensors",
                           "builtin.hud.health",
                           "builtin.hud.theme",
                           "builtin.hud.auth",
                           "builtin.stage.subtitle",
                           "builtin.chat",
                           "builtin.call",
                           "builtin.dynamics",
                           "builtin.auth",
                           "builtin.sensors",
                           "builtin.settings"}) {
        EXPECT_EQ(status(id)["source"], "builtin");
    }
    EXPECT_GE(list.size(), 14u);
    EXPECT_EQ(status("thirdparty.pomodoro")["source"], "thirdparty_json");
    EXPECT_FALSE(status("builtin.auth")["ui_visible"].get<bool>());
    EXPECT_FALSE(status("builtin.chat")["backend_ready"].get<bool>());
    // 维护内容现可隐藏；初始保持隐藏，避免干扰界面。
#if AGENTLUO_TEST_PANEL_ENABLED
    EXPECT_EQ(status("builtin.kernel_mgr")["source"], "debug_panel");
    EXPECT_FALSE(status("builtin.kernel_mgr")["ui_visible"].get<bool>());
    action("ui.set_visible", {{"plugin_id", "builtin.kernel_mgr"}, {"visible", true}});
    EXPECT_TRUE(status("builtin.kernel_mgr")["ui_visible"].get<bool>());
    action("ui.set_visible", {{"plugin_id", "builtin.kernel_mgr"}, {"visible", false}});
    EXPECT_FALSE(status("builtin.kernel_mgr")["ui_visible"].get<bool>());
#else
    EXPECT_THROW(status("builtin.kernel_mgr"), std::runtime_error);
#endif
    for (int i = 0; i < 3; ++i)
        manager.tick_all(1.0 / 60);
    EXPECT_TRUE(gui->snapshot()["headless"].get<bool>());
    EXPECT_GT(gui->snapshot()["overlay_frames"].get<int>(), 0);
    bool manifest = false;
    for (const auto& m : manager.list_modules())
        if (m.manifest.id == "ui_shell") {
            int count = 0;
            for (const auto& s : m.manifest.provides_services)
                if (s.service_id == IUiShellService::kServiceId || s.service_id == IUiActionService::kServiceId)
                    ++count;
            manifest = count == 2;
        }
    EXPECT_TRUE(manifest);
}
TEST_F(UiBuiltinIntegration, VisibilityDoesNotStopBackendAndBackendUnloadHidesUi) {
    manager.register_factory("ui_health_probe", [] {
        return new HealthModule;
    });
    ASSERT_TRUE(manager.load_module({"ui_health_probe"}));
    EXPECT_TRUE(status("builtin.hud.health")["backend_ready"].get<bool>());
    action("ui.set_visible", {{"plugin_id", "builtin.hud.health"}, {"visible", false}});
    EXPECT_TRUE(services.find<IDeviceHealthService>());
    EXPECT_FALSE(status("builtin.hud.health")["effectively_visible"].get<bool>());
    EXPECT_EQ(services.find<IDeviceHealthService>()->snapshot().soc_temp_celsius, 54);
    action("ui.set_visible", {{"plugin_id", "builtin.hud.health"}, {"visible", true}});
    EXPECT_TRUE(status("builtin.hud.health")["effectively_visible"].get<bool>());
    ASSERT_TRUE(manager.unload_module("ui_health_probe"));
    EXPECT_FALSE(status("builtin.hud.health")["backend_ready"].get<bool>());
    EXPECT_FALSE(status("builtin.hud.health")["effectively_visible"].get<bool>());
    EXPECT_TRUE(status("builtin.hud.health")["ui_visible"].get<bool>());
}
TEST_F(UiBuiltinIntegration, PomodoroActionsPublishOnceAndRemainQueryable) {
    int count = 0;
    auto subscription = events.subscribe<UiPluginActionEvent>([&](const auto& event) {
        EXPECT_EQ(event.plugin_id, "thirdparty.pomodoro");
        EXPECT_EQ(event.action_id, "pomo.toggle");
        EXPECT_EQ(event.payload.at("duration_minutes"), 25);
        ++count;
    });
    const Json request{{"plugin_id", "thirdparty.pomodoro"}, {"action_id", "pomo.toggle"},
                       {"payload", {{"duration_minutes", 25}}}};
    EXPECT_EQ(action("ui.plugin_action", request), request);
    EXPECT_EQ(action("ui.plugin_action"), request);
    EXPECT_EQ(gui->snapshot().at("last_plugin_action"), request);
    EXPECT_EQ(count, 1);
}
TEST_F(UiBuiltinIntegration, VoiceProfileActivatesOnModuleStart) {
#if AGENTLUO_TEST_PANEL_ENABLED
    ASSERT_TRUE(manager.unload_module("debug_panel"));
#endif
    ASSERT_TRUE(manager.unload_module("ui_shell"));
    const auto path = std::filesystem::path(AGENTLUO_UI_TEST_CONFIG_DIR) / "profiles/tspi3m-voice.json";
    std::ifstream input(path);
    const auto profile = Json::parse(input);
    for (const auto& spec : parse_module_specs(profile))
        if (spec.id == "ui_shell")
            ASSERT_TRUE(manager.load_module(spec)) << manager.last_error();
    shell = services.find<IUiShellService>();
    ASSERT_TRUE(shell);
    const auto layout = shell->export_layout_config().at("layout");
    EXPECT_EQ(layout.at("layout_mode"), "voice");
    EXPECT_EQ(layout.at("navigation"), "none");
}
TEST_F(UiBuiltinIntegration, JsonHotLoadLayoutActionsAndPresetsRoundTrip) {
    Json manifest{{"plugin_id", "thirdparty.hot"},
                  {"title", "Hot"},
                  {"slot", "dock_drawer"},
                  {"schema", {{"blocks", Json::array({{{"type", "text"}, {"text", "Loaded"}}})}}}};
    const auto file = root / "config/ui_plugins/hot.json";
    {
        std::ofstream out(file);
        out << manifest.dump();
    }
    for (int i = 0; i < 70; ++i)
        manager.tick_all(1.0 / 60);
    EXPECT_TRUE(status("thirdparty.hot")["backend_ready"].get<bool>());
    manifest["title"] = "Updated";
    action("ui.register_json_plugin", {{"manifest", manifest}});
    EXPECT_EQ(status("thirdparty.hot")["title"], "Updated");
    manifest["plugin_id"] = "thirdparty.manual";
    {
        std::ofstream out(root / "manual.json");
        out << manifest.dump();
    }
    action("ui.register_json_plugin", {{"path", (root / "manual.json").string()}});
    EXPECT_EQ(status("thirdparty.manual")["title"], "Updated");
    action("ui.set_order", {{"plugin_id", "thirdparty.manual"}, {"order", 3}});
    action("ui.set_slot", {{"plugin_id", "thirdparty.manual"}, {"slot", "hud_right"}});
    EXPECT_EQ(status("thirdparty.manual")["order"], 3);
    EXPECT_EQ(status("thirdparty.manual")["slot"], "hud_right");
    for (const auto* preset : {"rail_left", "bottom_dock", "zen"}) {
        action("ui.apply_preset", {{"preset", preset}});
        EXPECT_EQ(shell->export_layout_config()["layout"]["dock_position"],
                  std::string(preset) == "rail_left" ? "left" : "bottom");
    }
    EXPECT_FALSE(status("builtin.dynamics")["ui_visible"].get<bool>());
#if AGENTLUO_TEST_PANEL_ENABLED
    EXPECT_TRUE(status("builtin.kernel_mgr")["ui_visible"].get<bool>());
#endif
    action("ui.set_layout", {{"layout", {{"drawer_side", "left"}, {"stage_scale", 1.2}}}});
    action("ui.set_theme", {{"theme", "dark_moonlight"}});
    EXPECT_EQ(shell->current_theme(), "dark_moonlight");
#if AGENTLUO_TEST_PANEL_ENABLED
    action("ui.open_drawer", {{"plugin_id", "builtin.kernel_mgr"}});
    EXPECT_EQ(shell->active_drawer(), "builtin.kernel_mgr");
#endif
    action("ui.close_drawer");
    EXPECT_TRUE(shell->active_drawer().empty());
    const auto layout = action("ui.export_layout");
    EXPECT_EQ(layout["layout"]["drawer_side"], "left");
    action("ui.save_layout");
    std::ifstream saved(root / "data/ui_layout.json");
    ASSERT_TRUE(saved);
    EXPECT_EQ(Json::parse(saved)["layout"], layout["layout"]);
}
TEST_F(UiBuiltinIntegration, HiddenSensorsStillDriveThemeAndShutdownQuiescesBothServices) {
    shell->set_plugin_visible("builtin.sensors", false);
    std::thread producer([&] {
        events.publish(SensorEvent{"temperature", {{"celsius", 23.5}}});
        events.publish(SensorEvent{"light", {{"lux", 12}}});
    });
    producer.join();
    EXPECT_EQ(shell->current_theme(), "dark_moonlight");
    EXPECT_EQ(gui->snapshot()["sensors"]["temperature"]["celsius"], 23.5);
    events.publish(SensorEvent{"light", {{"lux", 400}}});
    EXPECT_EQ(shell->current_theme(), "light_tianyi");
#if AGENTLUO_TEST_PANEL_ENABLED
    ASSERT_TRUE(manager.unload_module("debug_panel"));
#endif
    ASSERT_TRUE(manager.unload_module("ui_shell"));
    EXPECT_FALSE(services.find<IUiShellService>());
    EXPECT_FALSE(services.find<IUiActionService>());
    EXPECT_TRUE(shell->list_plugins().empty());
    EXPECT_THROW(action("ui.list_plugins"), std::runtime_error);
    const auto state = gui->snapshot();
    events.publish(SensorEvent{"temperature", {{"celsius", 99}}});
    EXPECT_EQ(gui->snapshot()["sensors"], state["sensors"]);
    shell.reset();
    gui.reset();
    manager.tick_all(0);
    const auto path = (std::filesystem::path(AGENTLUO_TEST_MODULE_DIR) / "libmod_ui_shell.so").string();
    auto* mapped = dlopen(path.c_str(), RTLD_NOW | RTLD_NOLOAD);
    EXPECT_EQ(mapped, nullptr);
    if (mapped)
        dlclose(mapped);
}
TEST_F(UiBuiltinIntegration, GatewaySwitchPublishesActionAndUsesReportedState) {
    services.register_service<ILocalIpcService>(std::make_shared<ILocalIpcService>());
    EXPECT_TRUE(status("builtin.sensors")["backend_ready"].get<bool>());
    Json command;
    auto sub = events.subscribe<UiPluginActionEvent>([&](const auto& e) {
        if (e.plugin_id == "builtin.sensors" && e.action_id == "gateway.set")
            command = e.payload;
    });
    action("sensors.switch", {{"id", "desk_light"}, {"value", true}});
    EXPECT_EQ(command["id"], "desk_light");
    EXPECT_TRUE(command["value"].get<bool>());
    EXPECT_FALSE(gui->snapshot()["sensors"].contains("gateway"));
    events.publish(SensorEvent{"gateway", {{"desk_light", {{"on", true}}}}});
    EXPECT_TRUE(gui->snapshot()["sensors"]["gateway"]["desk_light"]["on"].get<bool>());
    services.unregister_service<ILocalIpcService>();
    EXPECT_FALSE(status("builtin.sensors")["backend_ready"].get<bool>());
}
}
