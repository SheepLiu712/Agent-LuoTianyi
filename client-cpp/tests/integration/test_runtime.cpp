/**
 * 独立编译宿主实现，验证全局路径覆盖、模块独立目录以及信号退出期间的回调寿命。
 * test_runtime 编译信号回归时对 src/runtime/loop.cpp 定义 AGENTLUO_RUNTIME_LOOP_TESTING。
 */
#include <agentluo/contracts/system.hpp>
#include <agentluo/contracts/json.hpp>
#include <optional>
#include <string>
#include <utility>
#include <options.hpp>
#include <profile.hpp>
#include <runtime.hpp>
#include "kernel_control_fixture.hpp"
#include <agentluo/kernel/module_manager.hpp>
#include <chrono>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <future>
#include <iostream>
#include <sstream>
#include <stdexcept>
#include <thread>
#ifndef _WIN32
#include <pthread.h>
#include <unistd.h>
#endif

namespace {
using Json = nlohmann::json;
namespace fs = std::filesystem;
using namespace std::chrono_literals;

void require(bool condition, const std::string& message) {
    if (!condition)
        throw std::runtime_error(message);
}

struct Environment {
    std::string key;
    std::optional<std::string> saved;
    explicit Environment(std::string name) : key(std::move(name)) {
        if (const auto* value = std::getenv(key.c_str()))
            saved = value;
        set({});
    }
    void set(const std::string& value) const {
#ifdef _WIN32
        require(_putenv_s(key.c_str(), value.c_str()) == 0, "environment update failed");
#else
        require((value.empty() ? ::unsetenv(key.c_str()) : ::setenv(key.c_str(), value.c_str(), 1)) == 0,
                "environment update failed");
#endif
    }
    ~Environment() {
        set(saved.value_or(std::string{}));
    }
};

struct Workspace {
    fs::path original{fs::current_path()};
    fs::path root{
        fs::temp_directory_path() /
        ("agentluo-runtime-test-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()))};
    fs::path base{root / "bin"};
    Workspace() {
        fs::create_directories(base);
        fs::create_directories(root / "cwd-one");
        fs::create_directories(root / "cwd-two");
    }
    ~Workspace() {
        fs::current_path(original);
        // 仅删除本测试创建并核验位于系统临时目录的唯一目录。
        const auto resolved = fs::absolute(root).lexically_normal();
        if (resolved.parent_path() == fs::absolute(fs::temp_directory_path()).lexically_normal() &&
            resolved.filename().string().starts_with("agentluo-runtime-test-")) {
            std::error_code error;
            fs::remove_all(resolved, error);
        }
    }
};

Json modules() {
    auto result = Json::array();
    for (const auto* id : {"auth",
                           "sync_sqlite",
                           "sync_memory",
                           "avatars",
                           "local_ux",
                           "ui_shell",
                           "diagnostics",
                           "chat_ws",
                           "call",
                           "dynamics",
                           "preferences",
                           "data_transfer",
                           "client_llm",
                           "device_health",
                           "local_ipc"})
        result.push_back({{"id", id},
                          {"config",
                           {{"data_dir", std::string(id) + "/data"},
                            {"cache_dir", std::string(id) + "/cache"},
                            {"ca_file", std::string(id) + "/ca.pem"}}}});
    result[0]["config"]["credentials_path"] = "separate/credentials.enc";
    return result;
}

void write_profile(const agentluo::runtime::RuntimeOptions& options, const Json& profile) {
    std::ofstream output(options.config_path);
    output << profile.dump();
    require(output.good(), "profile write failed");
}

std::string from_base(const Workspace& workspace, const std::string& value) {
    return (workspace.base / value).lexically_normal().string();
}

void check_global(const agentluo::runtime::RuntimeProfile& profile, const Workspace& workspace, const std::string& source) {
    const auto data = from_base(workspace, source + "/data");
    const auto cache = from_base(workspace, source + "/cache");
    const auto ca = from_base(workspace, source + "/ca.pem");
    require(profile.paths.data_dir == data, "global data precedence/base mismatch");
    require(profile.paths.cache_dir == cache, "global cache precedence/base mismatch");
    require(profile.paths.ca_file == ca, "global CA precedence/base mismatch");
    for (const auto& item : profile.config.at("modules")) {
        const auto& config = item.at("config");
        require(config.at("data_dir") == data, item.at("id").get<std::string>() + " lost DATA override");
        require(config.at("cache_dir") == cache, item.at("id").get<std::string>() + " lost CACHE override");
        require(config.at("ca_file") == ca, item.at("id").get<std::string>() + " lost CA override");
    }
    require(profile.config.at("modules").at(0).at("config").at("credentials_path") ==
                from_base(workspace, "separate/credentials.enc"),
            "explicit credentials filename must remain independent");
}

void test_paths() {
    Environment data("AGENTLUO_DATA_DIR"), cache("AGENTLUO_CACHE_DIR"), ca("AGENTLUO_CA_FILE");
    Environment config_env("AGENTLUO_CONFIG_DIR"), runtime_env("AGENTLUO_RUNTIME_DIR");
    Environment module_env("AGENTLUO_MODULE_DIR"), socket_env("AGENTLUO_SOCKET_PATH"),
        server_env("AGENTLUO_SERVER_URL");
    Workspace workspace;
    Environment home_env("HOME");
    home_env.set(workspace.root.string());
    agentluo::runtime::RuntimeOptions options;
    options.base = workspace.base;
    options.config_path = workspace.root / "profile.json";
    Json input{{"modules", modules()},
               {"runtime_paths",
                {{"data_dir", "profile/data"}, {"cache_dir", "profile/cache"}, {"ca_file", "profile/ca.pem"}}}};
    write_profile(options, input);
    for (const auto* cwd : {"cwd-one", "cwd-two"}) {
        fs::current_path(workspace.root / cwd);
        check_global(agentluo::runtime::load_profile(options), workspace, "profile");
        require(!std::getenv("AGENTLUO_CA_FILE"), "profile load must not manufacture an ENV override");
        data.set("env/data");
        cache.set("env/cache");
        ca.set("env/ca.pem");
        check_global(agentluo::runtime::load_profile(options), workspace, "env");
        options.cli_data_dir = "cli/data";
        options.cli_cache_dir = "cli/cache";
        options.cli_ca_file = "cli/ca.pem";
        check_global(agentluo::runtime::load_profile(options), workspace, "cli");
        options.cli_data_dir.reset();
        options.cli_cache_dir.reset();
        options.cli_ca_file.reset();
        data.set({});
        cache.set({});
        ca.set({});
    }
    input.erase("runtime_paths");
    write_profile(options, input);
    // 三种路径分别覆盖，证明一个全局开关不会误覆盖另外两项模块配置。
    for (const auto* key : {"data_dir", "cache_dir", "ca_file"}) {
        for (int source = 0; source != 3; ++source) {
            auto single = input;
            auto* cli = key == std::string("data_dir")    ? &options.cli_data_dir
                        : key == std::string("cache_dir") ? &options.cli_cache_dir
                                                          : &options.cli_ca_file;
            const auto* environment = key == std::string("data_dir")    ? &data
                                      : key == std::string("cache_dir") ? &cache
                                                                        : &ca;
            if (source == 0)
                single["runtime_paths"][key] = "only-one";
            else if (source == 1)
                environment->set("only-one");
            else
                *cli = "only-one";
            write_profile(options, single);
            const auto selected = agentluo::runtime::load_profile(options);
            for (const auto& item : selected.config.at("modules")) {
                const auto id = item.at("id").get<std::string>();
                const auto& config = item.at("config");
                for (const auto* candidate : {"data_dir", "cache_dir", "ca_file"}) {
                    const auto suffix = candidate == std::string("data_dir")    ? "/data"
                                        : candidate == std::string("cache_dir") ? "/cache"
                                                                                : "/ca.pem";
                    require(config.at(candidate) ==
                                from_base(workspace, key == std::string(candidate) ? "only-one" : id + suffix),
                            "independent override flags crossed");
                }
            }
            cli->reset();
            environment->set({});
        }
    }
    input["runtime_paths"] = {{"data_dir", ""}, {"cache_dir", ""}, {"ca_file", ""}};
    write_profile(options, input);
    for (const auto* cwd : {"cwd-one", "cwd-two"}) {
        fs::current_path(workspace.root / cwd);
        const auto profile = agentluo::runtime::load_profile(options);
        for (const auto& item : profile.config.at("modules")) {
            const auto id = item.at("id").get<std::string>();
            const auto& config = item.at("config");
            require(config.at("data_dir") == from_base(workspace, id + "/data"), "independent DATA changed");
            require(config.at("cache_dir") == from_base(workspace, id + "/cache"), "independent CACHE changed");
            require(config.at("ca_file") == from_base(workspace, id + "/ca.pem"), "independent CA changed");
        }
        require(profile.paths.data_dir == from_base(workspace, "auth/data"), "diagnostic DATA differs from auth");
        require(profile.paths.cache_dir == from_base(workspace, "sync_sqlite/cache"), "diagnostic CACHE differs");
        require(profile.paths.ca_file == from_base(workspace, "auth/ca.pem"), "diagnostic CA differs from auth");
        for (const auto& item : profile.config.at("modules"))
            if (item.at("id") == "diagnostics") {
                require(item.at("config").at("profile_path") == options.config_path.string(),
                        "diagnostic profile path differs");
            } else if (item.at("id") == "ui_shell") {
                require(!item.at("config").contains("profile_path"), "UI must not receive profile path");
                require(!item.at("config").contains("effective_module_configs"),
                        "UI must not receive module configurations");
            }
        agentluo::EventBus events;
        agentluo::ServiceRegistry services;
        agentluo::ModuleManager manager(events, services);
        std::ostringstream diagnostic;
        auto* previous = std::cout.rdbuf(diagnostic.rdbuf());
        agentluo::runtime::print_diagnostics(manager, services, profile, true);
        std::cout.rdbuf(previous);
        require(diagnostic.str().find("ModulePaths: avatars data_dir=" + from_base(workspace, "avatars/data")) !=
                    std::string::npos,
                "diagnostics must report effective independent module path");
    }
    for (const auto& invalid : {Json::array(), Json{{"modules", Json::array({"auth"})}}}) {
        write_profile(options, invalid);
        bool rejected = false;
        try {
            agentluo::runtime::load_profile(options);
        } catch (const std::runtime_error&) {
            rejected = true;
        }
        require(rejected, "profile and module entries must be objects");
    }
    write_profile(options, {{"modules", Json::array({{{"id", "auth"}}, {{"id", "avatars"}},
                                                     {{"id", "sync_memory"}}, {{"id", "chat_ws"}}})}});
    const auto defaults = agentluo::runtime::load_profile(options);
    for (const auto& item : defaults.config.at("modules")) {
        require(item.at("config").at("data_dir") == defaults.paths.data_dir, "default DATA mismatch");
        require(item.at("config").at("cache_dir") == defaults.paths.cache_dir, "default CACHE mismatch");
    }
    char program[] = "agentluo-cpp", ca_flag[] = "--ca-file", ca_value[] = "cli/ca.pem";
    char data_flag[] = "--data-dir", data_value[] = "cli/data", cache_flag[] = "--cache-dir",
         cache_value[] = "cli/cache";
    char* argv[]{program, ca_flag, ca_value, data_flag, data_value, cache_flag, cache_value};
    const auto parsed = agentluo::runtime::parse_options(7, argv);
    require(parsed.cli_ca_file == "cli/ca.pem" && parsed.cli_data_dir == "cli/data" &&
                parsed.cli_cache_dir == "cli/cache",
            "path CLI option missing");
    options.cli_ca_file = (workspace.root / "absolute-ca.pem").string();
    require(agentluo::runtime::load_profile(options).paths.ca_file == *options.cli_ca_file,
            "absolute CLI CA must retain its location");
}

void test_control_provider_lifetime() {
    agentluo::EventBus events;
    agentluo::ServiceRegistry services;
    agentluo::ModuleManager manager(events, services);
    agentluo::test::KernelControlFixture control(manager, services);
    require(bool(control.service), "host must register the production control provider before loading modules");
    agentluo::ResourceScope scope({"ui_shell", {}});
    auto pending = control.service->list();
    control.provider.shutdown();
    require(pending.wait_for(0s) == std::future_status::ready && !pending.get().ok(),
            "host shutdown must cancel pending control without ticks");
    require(!services.contains(agentluo::IKernelControlService::kServiceId), "host must unregister control");
}

void test_call_module_id() {
    class CallModule final : public agentluo::IModule {
      public:
        agentluo::ModuleManifest manifest() const override {
            return agentluo::ModuleManifest{"call"};
        }
        void init(agentluo::ModuleContext&) override {}
        void start() override {}
        void stop() override {}
        void shutdown() override {}
    };
    Workspace workspace;
    agentluo::EventBus events;
    agentluo::ServiceRegistry services;
    agentluo::ModuleManager manager(events, services, workspace.root / "modules");
    manager.register_factory("call", [] { return new CallModule; });
    require(manager.load_module({"call"}).ok(), "call factory must load with the module ID");
    const auto loaded = manager.list_modules();
    require(loaded.size() == 1 && loaded.front().manifest.id == "call" && loaded.front().state == "started",
            "call factory must report the module ID and started state");
    require(manager.unload_module("call").ok(), "call must unload by its module ID");
    manager.register_factory("mismatched", [] { return new CallModule; });
    require(!manager.load_module({"mismatched"}), "factory and manifest IDs must match");
    require(manager.last_error().find("module manifest ID/API mismatch: mismatched") != std::string::npos,
            "expected manifest identity rejection");
    require(manager.list_modules().empty(), "rejected factory must leave no loaded module");
}

#ifndef _WIN32
struct LoopGate {
    std::promise<void> ready, entered, release;
    std::shared_future<void> released{release.get_future().share()};
    std::weak_ptr<void> state;
    std::shared_ptr<agentluo::OwnerDispatcher> dispatcher;
};
LoopGate* loop_gate{};

void test_signal_callback_lifetime() {
    sigset_t signals, previous;
    sigemptyset(&signals);
    sigaddset(&signals, SIGTERM);
    require(pthread_sigmask(SIG_BLOCK, &signals, &previous) == 0, "signal mask failed");
    LoopGate gate;
    loop_gate = &gate;
    agentluo::EventBus events;
    auto ready = gate.ready.get_future();
    auto entered = gate.entered.get_future();
    std::promise<void> stopped;
    auto stop_result = stopped.get_future();
    std::thread host([&] {
        try {
            agentluo::ServiceRegistry services;
            agentluo::ModuleManager manager(events, services);
            gate.dispatcher = manager.owner_dispatcher();
            agentluo::runtime::run_ticks(manager, events, signals);
            stopped.set_value();
        } catch (...) {
            stopped.set_exception(std::current_exception());
        }
    });
    if (ready.wait_for(5s) != std::future_status::ready)
        std::abort();
    std::promise<std::thread::id> executed;
    auto execution = executed.get_future();
    const auto posted = gate.dispatcher->post([&] { executed.set_value(std::this_thread::get_id()); });
    const bool woke = posted == agentluo::OwnerDispatchCode::Accepted &&
                      execution.wait_for(2s) == std::future_status::ready && execution.get() == host.get_id();
    std::thread publisher([&] {
        events.publish(agentluo::SensorEvent{"display.state", {{"frame_ms", 1000}}});
    });
    if (entered.wait_for(5s) != std::future_status::ready)
        std::abort();
    // 回调已跨过订阅入口且阻塞，SIGTERM 必须能使宿主返回，同时共享对象仍存活。
    const bool signal_sent = ::kill(::getpid(), SIGTERM) == 0;
    const bool stopped_in_time = stop_result.wait_for(5s) == std::future_status::ready;
    const bool retained = !gate.state.expired();
    gate.release.set_value();
    publisher.join();
    if (!stopped_in_time)
        std::abort();
    host.join();
    stop_result.get();
    const bool destroyed = gate.state.expired();
    loop_gate = nullptr;
    require(pthread_sigmask(SIG_SETMASK, &previous, nullptr) == 0, "signal restore failed");
    require(woke, "owner queue failed to wake an idle host without tick modules");
    require(signal_sent && retained && destroyed, "in-flight callback state lifetime is invalid");
}
#endif
}

#ifndef _WIN32
namespace agentluo::runtime::test {
void tick_ready(std::weak_ptr<void> state) {
    loop_gate->state = std::move(state);
    loop_gate->ready.set_value();
}
void sensor_entered() {
    loop_gate->entered.set_value();
    loop_gate->released.wait();
}
}
#endif

int main() {
    try {
        test_paths();
        std::cout << "PASS host path precedence, independent paths, CWD and diagnostics\n";
        test_call_module_id();
        test_control_provider_lifetime();
        std::cout << "PASS call module ID, old-ID rejection and manifest mismatch\n";
#ifndef _WIN32
        test_signal_callback_lifetime();
        std::cout << "PASS SIGTERM with blocked in-flight SensorEvent callback\n";
#else
        std::cout << "SKIP POSIX SIGTERM callback lifetime (Windows)\n";
#endif
        return 0;
    } catch (const std::exception& error) {
        std::cerr << "FAIL " << error.what() << '\n';
        return 1;
    }
}
