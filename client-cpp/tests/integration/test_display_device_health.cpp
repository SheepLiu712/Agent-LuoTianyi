/**
 * 依赖显示与设备健康模块，验证输入转换、资源采样和预算告警路径。
 */
#include <agentluo/support/module_config.hpp>
#include <agentluo/contracts/ui_action.hpp>
#include <agentluo/contracts/display_input.hpp>
#include <agentluo/contracts/live2d.hpp>
#include <agentluo/contracts/render_overlay.hpp>
#include <agentluo/contracts/device_health.hpp>
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/diagnostics.hpp>
#include <agentluo/contracts/display.hpp>
#include <agentluo/contracts/system.hpp>
#include <agentluo/contracts/json.hpp>
#include <agentluo/kernel/kernel_events.hpp>
#include <cstdint>
#include <future>
#include <stdexcept>
#include <string>
#include <vector>
#include <agentluo/kernel/module_manager.hpp>
#include "kernel_control_fixture.hpp"
#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <cstdlib>
#include <dlfcn.h>
#include <filesystem>
#include <fstream>
#include <gtest/gtest.h>
#include <limits>
#include <mutex>
#include <thread>
#include <sys/statvfs.h>
#include <unistd.h>

namespace {
using namespace agentluo;
using namespace std::chrono_literals;
namespace fs = std::filesystem;
class DisplayDeviceHealth : public ::testing::Test {
  protected:
    EventBus bus;
    ServiceRegistry services;
    ModuleManager manager{bus, services, AGENTLUO_TEST_MODULE_DIR, agentluo::validate_contracts_abi};
    test::KernelControlFixture control_host{manager, services};
    fs::path temp;
    void SetUp() override {
        char pattern[] = "/tmp/agentluo-displaydevicehealth-XXXXXX";
        auto* path = ::mkdtemp(pattern);
        ASSERT_NE(path, nullptr);
        temp = path;
        RuntimePaths paths;
        paths.data_dir = temp.string();
        manager.set_runtime_paths(paths);
    }
    void TearDown() override {
        manager.unload_all();
        manager.tick_all(0);
        manager.tick_all(0);
        if (!temp.empty())
            fs::remove_all(temp);
    }
    void tick(int count = 1) {
        for (int i = 0; i < count; ++i)
            manager.tick_all(1.0 / 60);
    }
    void write(const std::string& relative, const std::string& text) {
        const auto path = temp / relative;
        fs::create_directories(path.parent_path());
        const auto pending = path.string() + ".tmp";
        {
            std::ofstream out(pending);
            ASSERT_TRUE(out);
            out << text;
        }
        fs::rename(pending, path);
    }
    Json health_config(long long interval = 0) {
        return {{"proc_root", (temp / "proc").string()},
                {"sys_root", (temp / "sys").string()},
                {"poll_interval_ms", interval},
                {"resource_budget", {{"min_free_ram_mib", 2}, {"min_free_disk_mib", 1e20}, {"max_temp_c", 80}}}};
    }
    void health_files() {
        write("proc/meminfo",
              "MemTotal: 4096 kB\nMemFree: 256 kB\nMemAvailable: 1024 kB\nSwapTotal: 2048 kB\nSwapFree: 512 "
              "kB\nHugePages_Total: 0\n");
        write("proc/stat", "cpu 100 0 100 800 0 0 0 0 9999 9999\ncpu0 100 0 100 800\n");
        write("proc/asound/cards",
              " 0 [TestCard       ]: test - TestCard\n                      TestCard details\n 2 [OtherCard      ]: "
              "test - OtherCard\n");
        write("sys/class/thermal/thermal_zone0/temp", "85000\n");
        write("sys/class/thermal/thermal_zone1/temp", "45000\n");
        write("sys/class/net/wlan0/operstate", "up\n");
        write("sys/class/net/eth0/operstate", "down\n");
        write("sys/class/net/lo/operstate", "up\n");
    }
    void expect_unmapped(const std::string& module) {
        tick(2);
        const auto path = (fs::path(AGENTLUO_TEST_MODULE_DIR) / ("libmod_" + module + ".so")).string();
        void* mapped = ::dlopen(path.c_str(), RTLD_NOW | RTLD_NOLOAD);
        EXPECT_EQ(mapped, nullptr) << module << " still mapped";
        if (mapped)
            ::dlclose(mapped);
    }
};
#if AGENTLUO_TEST_HAS_DISPLAY && AGENTLUO_TEST_HAS_LIVE2D
TEST_F(DisplayDeviceHealth, DisplayHostDrivesLive2DInputLayersAndExplicitStubDegradation) {
    EXPECT_FALSE(manager.load_module({"live2d"}));
    std::vector<ModuleDegradedEvent> degraded;
    auto degradation = bus.subscribe<ModuleDegradedEvent>([&](const auto& e) {
        if (e.module_id == "live2d")
            degraded.push_back(e);
    });
    ASSERT_TRUE(manager.load_module({"display_sdl2", {}, agentluo::encode_module_config({{"headless_test", true}})})) << manager.last_error();
    auto display = services.find<IDisplayHost>();
    auto overlay = services.find<IRenderOverlayHost>();
    ASSERT_TRUE(display);
    ASSERT_TRUE(overlay);
    EXPECT_EQ(display->capabilities().backend, DisplayBackendType::Headless);
    EXPECT_TRUE(display->capabilities().headless_test);
    EXPECT_FALSE(display->capabilities().supports_gles3);
    EXPECT_EQ(display->native_handle("sdl_window"), nullptr);
    EXPECT_EQ(display->native_handle("gl_context"), nullptr);
    EXPECT_EQ(display->native_handle("unknown"), nullptr);
    EXPECT_EQ(display->drawable_size(), std::make_pair(1024, 768));
    ASSERT_TRUE(manager.load_module({"live2d"})) << manager.last_error();
    auto live = services.find<ILive2DService>();
    ASSERT_TRUE(live);
    EXPECT_EQ(live->status().backend, "stub");
    EXPECT_TRUE(live->status().degraded);
    EXPECT_FALSE(live->status().degraded_reason.empty());
    EXPECT_NE(std::find_if(degraded.begin(),
                           degraded.end(),
                           [&](const auto& e) {
                               return e.detail == live->status().degraded_reason;
                           }),
              degraded.end());
    // 没有 SDK 时，即使在无窗口宿主上也明确返回此原因。
    const auto reason = live->status().degraded_reason;
    EXPECT_TRUE(reason == "cubism_sdk_unavailable" || reason == "model_file_missing");
    std::vector<std::string> order;
    display->register_render_layer("later", 20, [&](int, int, double) {
        EXPECT_EQ(live->status().rendered_frames, 1u);
        order.push_back("later");
    });
    display->register_render_layer("earlier", 5, [&](int w, int h, double) {
        EXPECT_EQ(w, 1024);
        EXPECT_EQ(h, 768);
        EXPECT_EQ(live->status().rendered_frames, 0u);
        order.push_back("earlier");
    });
    overlay->register_overlay("overlay", [&](int, int, double) {
        order.push_back("overlay");
    });
    tick();
    EXPECT_EQ(order, (std::vector<std::string>{"earlier", "later", "overlay"}));
    display->unregister_render_layer("earlier");
    display->unregister_render_layer("later");
    overlay->unregister_overlay("overlay");
    std::vector<TouchEvent> touches;
    auto touch = bus.subscribe<TouchEvent>([&](const auto& e) {
        touches.push_back(e);
    });
    bool consume = true;
    display->register_input_listener("capture", 100, [&](const DisplayInputEvent& e) {
        EXPECT_EQ(e.kind, DisplayInputEvent::Kind::PointerDown);
        EXPECT_FLOAT_EQ(e.norm_x, .5f);
        return consume;
    });
    EXPECT_TRUE(display->simulate_pointer_down(.5f, .3f));
    EXPECT_TRUE(touches.empty());
    consume = false;
    EXPECT_TRUE(display->simulate_pointer_down(.5f, .3f));
    ASSERT_EQ(touches.size(), 1u);
    EXPECT_EQ(touches.back().region, "头");
    overlay->register_sdl_event_filter("capture", [](const void*) {
        return true;
    });
    EXPECT_TRUE(display->simulate_pointer_down(.5f, .3f));
    EXPECT_EQ(touches.size(), 1u);
    overlay->unregister_sdl_event_filter("capture");
    display->unregister_input_listener("capture");
    EXPECT_EQ(live->simulate_click(.3f, .7f), "手");
    EXPECT_EQ(live->simulate_click(.5f, .7f), "身体");
    EXPECT_FALSE(display->simulate_pointer_down(-1, .5f));
    EXPECT_FALSE(display->simulate_pointer_down(std::numeric_limits<float>::quiet_NaN(), .5f));
    EXPECT_EQ(touches.size(), 3u);
    display->set_transparent(false);
    EXPECT_FALSE(live->status().transparent);
    EXPECT_FALSE(manager.unload_module("display_sdl2"));
    ASSERT_TRUE(manager.unload_module("live2d"));
    EXPECT_TRUE(services.find<IDisplayHost>());
    const auto frames = live->status().rendered_frames;
    tick();
    EXPECT_EQ(live->status().rendered_frames, frames);
    live.reset();
    expect_unmapped("live2d");
    ASSERT_TRUE(manager.unload_module("display_sdl2"));
    display.reset();
    overlay.reset();
    expect_unmapped("display_sdl2");
}
#endif
#if AGENTLUO_TEST_HAS_DISPLAY && AGENTLUO_TEST_HAS_UI_SHELL
TEST_F(DisplayDeviceHealth, UiActionMountsAndHotUnloadsWithoutLive2D) {
    ASSERT_TRUE(manager.load_module({"display_sdl2", {}, agentluo::encode_module_config({{"headless_test", true}})})) << manager.last_error();
    ASSERT_TRUE(manager.load_module({"ui_shell"})) << manager.last_error();
    EXPECT_FALSE(services.find<ILive2DService>());
    auto gui = services.find<IUiActionService>();
    auto display = services.find<IDisplayHost>();
    ASSERT_TRUE(gui);
    ASSERT_TRUE(display);
    tick(3);
    EXPECT_TRUE(gui->snapshot()["running"].get<bool>());
    EXPECT_EQ(gui->snapshot()["overlay_frames"], Json(3));
    EXPECT_FALSE(display->simulate_pointer_down(.5f, .3f));
    EXPECT_EQ(gui->snapshot()["filter_events"], Json(1));
    EXPECT_FALSE(manager.unload_module("display_sdl2"));
    display->set_transparent(false);
    auto unload = gui->submit("gui.unload");
    tick();
    ASSERT_EQ(unload.wait_for(0ms), std::future_status::ready);
    EXPECT_TRUE(unload.get()["unloaded"].get<bool>());
    EXPECT_TRUE(display->is_transparent());
    EXPECT_FALSE(services.find<IUiActionService>());
    const auto stopped = gui->snapshot();
    tick(3);
    display->simulate_pointer_down(.5f, .3f);
    EXPECT_EQ(gui->snapshot()["overlay_frames"], stopped["overlay_frames"]);
    EXPECT_EQ(gui->snapshot()["filter_events"], stopped["filter_events"]);
    gui.reset();
    expect_unmapped("ui_shell");
    ASSERT_TRUE(manager.load_module({"ui_shell"}));
    ASSERT_TRUE(manager.unload_module("ui_shell"));
    expect_unmapped("ui_shell");
}
#endif
TEST_F(DisplayDeviceHealth, DeviceHealthParsesInjectedRootsCpuDeltasAndBudgetAlerts) {
    health_files();
    std::vector<ResourceBudgetAlertEvent> alerts;
    auto sub = bus.subscribe<ResourceBudgetAlertEvent>([&](const auto& e) {
        alerts.push_back(e);
        // 重入读取不得递归进入预算事件发布。
        if (auto health = services.find<IDeviceHealthService>())
            EXPECT_TRUE(health->snapshot().budget_exceeded);
    });
    ASSERT_TRUE(manager.load_module({"device_health", {}, agentluo::encode_module_config(health_config())})) << manager.last_error();
    auto health = services.find<IDeviceHealthService>();
    ASSERT_TRUE(health);
    auto first = health->snapshot();
    EXPECT_LT(first.cpu_usage_percent, 0);
    write("proc/stat", "cpu 300 0 300 900 0 0 0 0 9999 9999\n");
    const auto s = health->snapshot();
    EXPECT_DOUBLE_EQ(s.cpu_usage_percent, 80);
    EXPECT_TRUE(s.has_ram);
    EXPECT_TRUE(s.has_disk);
    EXPECT_EQ(s.mem_total_kib, 4096u);
    EXPECT_EQ(s.mem_available_kib, 1024u);
    EXPECT_EQ(s.swap_total_kib, 2048u);
    EXPECT_EQ(s.swap_free_kib, 512u);
    EXPECT_TRUE(s.has_temp);
    EXPECT_DOUBLE_EQ(s.soc_temp_celsius, 85);
    EXPECT_EQ(s.network_interfaces_up, (std::vector<std::string>{"wlan0"}));
    EXPECT_TRUE(s.alsa_devices_present);
    EXPECT_EQ(s.alsa_card_count, 2);
    EXPECT_EQ(s.disk_path, temp.string());
    struct statvfs disk{};
    ASSERT_EQ(::statvfs(temp.c_str(), &disk), 0);
    const auto size = disk.f_frsize ? disk.f_frsize : disk.f_bsize;
    EXPECT_EQ(s.disk_total_bytes, static_cast<std::uint64_t>(disk.f_blocks) * size);
    EXPECT_GT(s.disk_available_bytes, 0u);
    EXPECT_LE(s.disk_available_bytes, s.disk_total_bytes);
    EXPECT_TRUE(s.budget_exceeded);
    ASSERT_EQ(s.alerts.size(), 3u);
    ASSERT_FALSE(alerts.empty());
    EXPECT_EQ(alerts.size(), 1u);
    EXPECT_EQ(alerts.back().alerts, alerts.back().snapshot.alerts);
    EXPECT_EQ(alerts.back().snapshot.mem_total_kib, 4096u);
    EXPECT_EQ(health->budget_config(), health_config()["resource_budget"]);
    const auto json = health->snapshot_json();
    EXPECT_EQ(json.size(), 24u);
    for (const auto* key : {"has_ram",
                            "has_disk",
                            "temp_source",
                            "has_ambient_light",
                            "ambient_lux",
                            "has_power_supply",
                            "on_ac_power",
                            "battery_percent",
                            "battery_status",
                            "mem_total_kib",
                            "mem_available_kib",
                            "swap_total_kib",
                            "swap_free_kib",
                            "cpu_usage_percent",
                            "disk_total_bytes",
                            "disk_available_bytes",
                            "disk_path",
                            "soc_temp_celsius",
                            "has_temp",
                            "network_interfaces_up",
                            "alsa_devices_present",
                            "alsa_card_count",
                            "budget_exceeded",
                            "alerts"})
        EXPECT_TRUE(json.contains(key)) << key;
#if AGENTLUO_TEST_HAS_DIAGNOSTICS
    ASSERT_TRUE(manager.load_module({"diagnostics"})) << manager.last_error();
    auto diagnostics = services.find<IDiagnosticsService>();
    ASSERT_TRUE(diagnostics);
    auto future = diagnostics->execute_command("/health");
    ASSERT_EQ(future.wait_for(2s), std::future_status::ready);
    const auto result = future.get();
    EXPECT_TRUE(result.ok) << result.output;
    EXPECT_EQ(result.data.size(), json.size());
    for (const auto& item : json.items())
        EXPECT_TRUE(result.data.contains(item.key())) << item.key();
    for (const auto* key : {"mem_total_kib",
                            "mem_available_kib",
                            "swap_total_kib",
                            "swap_free_kib",
                            "disk_total_bytes",
                            "disk_path",
                            "soc_temp_celsius",
                            "has_temp",
                            "network_interfaces_up",
                            "alsa_devices_present",
                            "alsa_card_count",
                            "budget_exceeded"})
        EXPECT_EQ(result.data.at(key), json.at(key)) << key;
    EXPECT_EQ(result.data.at("alerts").size(), 3u);
    EXPECT_EQ(Json::parse(result.output), result.data);
    const auto control_command = [&](const std::string& line) {
        auto pending = diagnostics->execute_command(line);
        const auto deadline = std::chrono::steady_clock::now() + 2s;
        while (pending.wait_for(0ms) != std::future_status::ready) {
            if (std::chrono::steady_clock::now() >= deadline)
                throw std::runtime_error("diagnostics control timeout");
            tick();
            std::this_thread::sleep_for(1ms);
        }
        return pending.get();
    };
    const auto listed = control_command("/modules");
    ASSERT_TRUE(listed.ok) << listed.output;
    for (const auto& item : listed.data) {
        EXPECT_EQ(item.size(), 5u);
        EXPECT_FALSE(item.contains("config"));
        EXPECT_FALSE(item.contains("status_detail"));
    }
    const auto unloaded = control_command("/unload device_health");
    ASSERT_TRUE(unloaded.ok) << unloaded.output;
    EXPECT_EQ(unloaded.data, (Json{{"id", "device_health"}}));
    const auto audit = control_host.provider.audit();
    EXPECT_TRUE(std::any_of(audit.begin(), audit.end(), [](const auto& entry) {
        return entry.subject == "diagnostics" && entry.action == KernelControlAction::Unload &&
               entry.module == "device_health" && entry.code == KernelControlCode::Ok;
    }));
    auto missing = diagnostics->execute_command("/health");
    ASSERT_EQ(missing.wait_for(2s), std::future_status::ready);
    EXPECT_FALSE(missing.get().ok);
#else
    ASSERT_TRUE(manager.unload_module("device_health"));
#endif
    EXPECT_THROW(health->snapshot(), std::runtime_error);
    health.reset();
    expect_unmapped("device_health");
}
TEST_F(DisplayDeviceHealth, MissingHealthFilesUseSentinelsAndDisabledBudgets) {
    auto config = health_config();
    config["resource_budget"] = Json::object();
    config["disk_path"] = temp.string();
    ASSERT_TRUE(manager.load_module({"device_health", {}, agentluo::encode_module_config(config)})) << manager.last_error();
    auto health = services.find<IDeviceHealthService>();
    ASSERT_TRUE(health);
    const auto s = health->snapshot();
    EXPECT_EQ(s.mem_total_kib, 0u);
    EXPECT_FALSE(s.has_ram);
    EXPECT_TRUE(s.has_disk);
    EXPECT_FALSE(s.has_power_supply);
    EXPECT_FALSE(s.has_ambient_light);
    EXPECT_EQ(s.battery_percent, -1);
    EXPECT_EQ(s.battery_status, "Unknown");
    EXPECT_TRUE(s.temp_source.empty());
    EXPECT_LT(s.cpu_usage_percent, 0);
    EXPECT_FALSE(s.has_temp);
    EXPECT_DOUBLE_EQ(s.soc_temp_celsius, -1000);
    EXPECT_TRUE(s.network_interfaces_up.empty());
    EXPECT_FALSE(s.alsa_devices_present);
    EXPECT_EQ(s.alsa_card_count, 0);
    EXPECT_FALSE(s.budget_exceeded);
    EXPECT_TRUE(s.alerts.empty());
    ASSERT_TRUE(manager.unload_module("device_health"));
    health.reset();
    config["resource_budget"] = health_config()["resource_budget"];
    config["disk_path"] = (temp / "missing-disk").string();
    ASSERT_TRUE(manager.load_module({"device_health", {}, agentluo::encode_module_config(config)}));
    health = services.find<IDeviceHealthService>();
    ASSERT_TRUE(health);
    const auto unknown = health->snapshot();
    EXPECT_FALSE(unknown.has_disk);
    EXPECT_EQ(unknown.disk_total_bytes, 0u);
    EXPECT_EQ(unknown.disk_available_bytes, 0u);
    EXPECT_FALSE(unknown.budget_exceeded);
    EXPECT_TRUE(unknown.alerts.empty());
}
TEST_F(DisplayDeviceHealth, AmbientLightPublishesValidDirectAndScaledSamplesIncludingDarkness) {
    const std::string sensor = "sys/bus/iio/devices/iio:device3/in_illuminance_";
    write(sensor + "input", "0\n");
    write(sensor + "raw", "125\n");
    write(sensor + "scale", "0.25\n");
    std::vector<double> lux;
    auto sub = bus.subscribe<SensorEvent>([&](const auto& event) {
        if (event.kind != "ambient_light")
            return;
        lux.push_back(event.payload.at("lux").template get<double>());
        auto service = services.find<IDeviceHealthService>();
        ASSERT_TRUE(service);
        const auto current = service->snapshot();
        EXPECT_TRUE(current.has_ambient_light);
        EXPECT_DOUBLE_EQ(current.ambient_lux, lux.back());
    });
    ASSERT_TRUE(manager.load_module({"device_health", {}, encode_module_config(health_config())}));
    EXPECT_EQ(lux, (std::vector<double>{0.0}));
    auto health = services.find<IDeviceHealthService>();
    ASSERT_TRUE(health);
    fs::remove(temp / (sensor + "input"));
    EXPECT_DOUBLE_EQ(health->snapshot().ambient_lux, 31.25);
    write(sensor + "scale", "-0.5\n");
    write(sensor + "input", "25junk\n");
    EXPECT_FALSE(health->snapshot().has_ambient_light);
    EXPECT_EQ(lux, (std::vector<double>{0.0, 31.25}));
}

TEST_F(DisplayDeviceHealth, PowerSupplyTracksAcAndBatteryPresence) {
    const std::string power = "sys/class/power_supply/";
    write(power + "adapter/type", "Mains\n");
    write(power + "adapter/online", "1\n");
    write(power + "pack/type", "Battery\n");
    write(power + "pack/capacity", "67\n");
    write(power + "pack/status", "Charging\n");
    ASSERT_TRUE(manager.load_module({"device_health", {}, encode_module_config(health_config())}));
    auto health = services.find<IDeviceHealthService>();
    ASSERT_TRUE(health);
    const auto charging = health->snapshot();
    EXPECT_TRUE(charging.has_power_supply);
    EXPECT_TRUE(charging.on_ac_power);
    EXPECT_EQ(charging.battery_percent, 67);
    EXPECT_EQ(charging.battery_status, "Charging");
    write(power + "adapter/online", "0\n");
    write(power + "pack/capacity", "0\n");
    write(power + "pack/status", "Discharging\n");
    const auto empty = health->snapshot();
    EXPECT_TRUE(empty.has_power_supply);
    EXPECT_FALSE(empty.on_ac_power);
    EXPECT_EQ(empty.battery_percent, 0);
    EXPECT_EQ(empty.battery_status, "Discharging");
    write(power + "pack/present", "0\n");
    EXPECT_EQ(health->snapshot().battery_percent, -1);
    write(power + "adapter/online", "invalid\n");
    EXPECT_FALSE(health->snapshot().has_power_supply);
}

TEST_F(DisplayDeviceHealth, ProcessorZoneWinsAndHwmonBacksUpMissingThermalReadings) {
    write("sys/class/thermal/thermal_zone3/type", "SoC-thermal\n");
    write("sys/class/thermal/thermal_zone3/temp", "40500\n");
    write("sys/class/thermal/thermal_zone0/type", "gpu\n");
    write("sys/class/thermal/thermal_zone0/temp", "89000\n");
    write("sys/class/hwmon/hwmon2/name", "coretemp\n");
    write("sys/class/hwmon/hwmon2/temp2_input", "0\n");
    ASSERT_TRUE(manager.load_module({"device_health", {}, encode_module_config(health_config())}));
    auto health = services.find<IDeviceHealthService>();
    ASSERT_TRUE(health);
    const auto thermal = health->snapshot();
    EXPECT_DOUBLE_EQ(thermal.soc_temp_celsius, 40.5);
    EXPECT_NE(thermal.temp_source.find("SoC-thermal"), std::string::npos);
    fs::remove_all(temp / "sys/class/thermal");
    const auto fallback = health->snapshot();
    EXPECT_TRUE(fallback.has_temp);
    EXPECT_DOUBLE_EQ(fallback.soc_temp_celsius, 0);
    EXPECT_NE(fallback.temp_source.find("hwmon2/temp2_input"), std::string::npos);
    EXPECT_NE(fallback.temp_source.find("coretemp"), std::string::npos);
}

TEST_F(DisplayDeviceHealth, BudgetAlertsTrackThresholdsAndRearmAfterRecovery) {
    auto config = health_config();
    config["resource_budget"].erase("min_free_disk_mib");
    write("proc/meminfo", "MemAvailable: 0 kB\n");
    int count = 0;
    auto sub = bus.subscribe<ResourceBudgetAlertEvent>([&](const auto&) { ++count; });
    ASSERT_TRUE(manager.load_module({"device_health", {}, encode_module_config(config)}));
    auto health = services.find<IDeviceHealthService>();
    ASSERT_TRUE(health);
    EXPECT_TRUE(health->snapshot().has_ram);
    write("proc/meminfo", "MemAvailable: 128 kB\n");
    EXPECT_TRUE(health->snapshot().budget_exceeded);
    EXPECT_EQ(count, 1);
    write("sys/class/thermal/thermal_zone0/temp", "84000\n");
    EXPECT_EQ(health->snapshot().alerts.size(), 2u);
    EXPECT_EQ(count, 2);
    write("proc/meminfo", "MemAvailable: 4096 kB\n");
    EXPECT_EQ(health->snapshot().alerts.size(), 1u);
    EXPECT_EQ(count, 3);
    write("sys/class/thermal/thermal_zone0/temp", "70000\n");
    EXPECT_FALSE(health->snapshot().budget_exceeded);
    EXPECT_EQ(count, 3);
    write("sys/class/thermal/thermal_zone0/temp", "84000\n");
    EXPECT_TRUE(health->snapshot().budget_exceeded);
    EXPECT_EQ(count, 4);
}

TEST_F(DisplayDeviceHealth, PeriodicSamplerStopsAndReleasesItsDso) {
    health_files();
    std::mutex mutex;
    std::condition_variable wake;
    int count{};
    auto sub = bus.subscribe<ResourceBudgetAlertEvent>([&](const auto&) {
        std::lock_guard lock(mutex);
        ++count;
        wake.notify_all();
    });
    auto config = health_config(10);
    config["alert_repeat_interval_ms"] = 80;
    const auto started = std::chrono::steady_clock::now();
    ASSERT_TRUE(manager.load_module({"device_health", {}, encode_module_config(config)})) << manager.last_error();
    auto health = services.find<IDeviceHealthService>();
    ASSERT_TRUE(health);
    {
        std::unique_lock lock(mutex);
        ASSERT_TRUE(wake.wait_for(lock, 2s, [&] {
            return count >= 2;
        }));
        EXPECT_GE(std::chrono::steady_clock::now() - started, 80ms);
    }
    ASSERT_TRUE(manager.unload_module("device_health"));
    EXPECT_THROW(health->snapshot_json(), std::runtime_error);
    health.reset();
    expect_unmapped("device_health");
}
}
