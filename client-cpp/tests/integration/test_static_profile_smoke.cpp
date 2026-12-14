#include <agentluo/contracts/json.hpp>
#include <agentluo/kernel/kernel_events.hpp>
#include <agentluo/kernel/module_manager.hpp>
#include "control/control_provider.hpp"
#include <gtest/gtest.h>

#include <algorithm>
#include <chrono>
#include <filesystem>
#include <fstream>
#include <set>
#include <sstream>
#include <stdexcept>
#include <string>
#include <vector>

void agentluo_register_profile_modules(agentluo::ModuleManager& manager);

namespace {
using agentluo::Json;

struct TemporaryDirectory {
    std::filesystem::path path;
    ~TemporaryDirectory() {
        std::error_code error;
        std::filesystem::remove_all(path, error);
    }
};

std::set<std::string> csv_set(const char* value) {
    std::set<std::string> result;
    std::istringstream input(value);
    for (std::string id; std::getline(input, id, ',');)
        result.insert(id);
    return result;
}

Json profile_modules() {
    std::ifstream input(std::filesystem::path(AGENTLUO_TEST_BINARY_ROOT) / AGENTLUO_TEST_PROFILE);
    if (!input)
        throw std::runtime_error("Could not open smoke-test profile");
    return Json::parse(input).at("modules");
}

TEST(StaticProfileSmoke, RegistersEnabledFactoriesLoadsAndReleasesServices) {
    const auto all_ids = csv_set(AGENTLUO_ALL_IDS);
    const auto enabled_ids = csv_set(AGENTLUO_ENABLED_IDS);
    EXPECT_TRUE(std::includes(all_ids.begin(), all_ids.end(), enabled_ids.begin(), enabled_ids.end()));

    const auto unique = std::chrono::steady_clock::now().time_since_epoch().count();
    const auto workspace = std::filesystem::temp_directory_path() /
                          ("agentluo-static-profile-smoke-" + std::to_string(unique));
    ASSERT_TRUE(std::filesystem::create_directory(workspace));
    TemporaryDirectory cleanup{workspace};

    agentluo::EventBus events;
    agentluo::ServiceRegistry services;
    agentluo::ModuleManager manager(events, services, {});
    agentluo_register_profile_modules(manager);
    std::set<std::string> started, stopped;
    auto subscription = events.subscribe<agentluo::ModuleLifecycleEvent>([&](const auto& event) {
        if (event.state == "started")
            started.insert(event.module_id);
        if (event.state == "stopped")
            stopped.insert(event.module_id);
    });

    const auto configured = profile_modules();
    std::vector<agentluo::ModuleSpec> specs;
    std::set<std::string> expected;
    for (const auto& item : configured) {
        const auto id = item.at("id").get<std::string>();
        if (!item.value("enabled", true) && !(id == "sync_memory" && !enabled_ids.contains("sync_sqlite")))
            continue;
        if (!enabled_ids.contains(id))
            continue;
        expected.insert(id);
        auto config = item.value("config", Json::object());
        if (id == "display_sdl2")
            config["headless_test"] = true;
        else if (id == "audio")
            config["backend"] = "virtual";
        else if (id == "chat_ws")
            config["auto_connect"] = false;
        else if (id == "auth") {
            config["auto_login"] = false;
            config["server_url"] = "http://127.0.0.1:1";
        } else if (id == "pairing") {
            config["bind_address"] = "127.0.0.1";
            config["port"] = 0;
        } else if (id == "local_ipc")
            config["socket_path"] = (workspace / "agentluo.sock").string();
        specs.push_back({id, {}, {config.dump()}, true});
    }
    agentluo::RuntimePaths paths;
    paths.config_dir = (std::filesystem::path(AGENTLUO_TEST_BINARY_ROOT) / "config").string();
    paths.data_dir = (workspace / "data").string();
    paths.cache_dir = (workspace / "cache").string();
    paths.runtime_dir = workspace.string();
    paths.socket_path = (workspace / "agentluo.sock").string();
    manager.set_runtime_paths(std::move(paths));
    agentluo::runtime::KernelControlProvider control(manager, services);
    ASSERT_FALSE(specs.empty());
    const auto loaded = manager.load_modules(specs);
    ASSERT_TRUE(loaded) << loaded.detail;
    manager.tick_all(0.016);
    const auto modules = manager.list_modules();
    std::set<std::string> loaded_ids;
    for (const auto& module : modules) {
        loaded_ids.insert(module.manifest.id);
        EXPECT_TRUE(module.path.empty());
    }
    EXPECT_EQ(loaded_ids, expected);
    EXPECT_EQ(started, expected);
    control.shutdown();
    manager.unload_all();
    EXPECT_EQ(stopped, started);
    EXPECT_TRUE(manager.list_modules().empty());
    for (const auto& module : modules)
        for (const auto& service : module.manifest.provides_services)
            EXPECT_FALSE(services.contains(service.service_id)) << service.service_id;

    // Duplicate IDs are rejected. Probe after shutdown so the probes cannot supply missing factories.
    std::set<std::string> registered;
    for (const auto& id : all_ids) {
        try {
            manager.register_factory(id, []() -> agentluo::IModule* { return nullptr; });
        } catch (const std::invalid_argument&) {
            registered.insert(id);
        }
    }
    EXPECT_EQ(registered, enabled_ids);
}
} // namespace
