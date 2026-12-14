/**
 * 依赖真实本地 IPC 模块与 POSIX 进程，验证异常退出恢复、互斥及路径替换保护。
 */
#include <agentluo/support/module_config.hpp>
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/system.hpp>
#include <stdexcept>
#include <string>
#include "mod_local_ipc/unix_listener.hpp"
#include <agentluo/kernel/module_manager.hpp>
#include <control/control_provider.hpp>
#include "client.hpp"
#include <dlfcn.h>
#include <thread>
#include <algorithm>
#include <csignal>
#include <cstring>
#include <fcntl.h>
#include <fstream>
#include <gtest/gtest.h>
#include <sys/wait.h>
#include <unistd.h>

namespace {
using namespace agentluo;
using namespace agentluo::local_ipc_detail;
using namespace std::chrono_literals;

class LocalIpcLifecycle : public ::testing::Test {
  protected:
    std::filesystem::path root_;
    std::string path_;
    EventBus events_;
    ServiceRegistry services_;
    ModuleManager manager_{events_, services_, AGENTLUO_TEST_MODULE_DIR, agentluo::validate_contracts_abi};
    std::unique_ptr<runtime::KernelControlProvider> control_;
    pid_t child_{-1};

    void SetUp() override {
        auto pattern = (std::filesystem::temp_directory_path() / "agentluo-ipc-lifecycle-XXXXXX").string();
        ASSERT_NE(::mkdtemp(pattern.data()), nullptr);
        root_ = pattern;
        path_ = (root_ / "control.sock").string();
    }

    void stop_child() {
        if (child_ > 0) {
            ::kill(child_, SIGKILL);
            int status{};
            while (::waitpid(child_, &status, 0) < 0 && errno == EINTR) {
            }
            child_ = -1;
        }
    }

    void TearDown() override {
        stop_child();
        manager_.unload_all();
        control_.reset();
        if (!root_.empty() && root_.parent_path() == std::filesystem::temp_directory_path() &&
            root_.filename().string().starts_with("agentluo-ipc-lifecycle-"))
            std::filesystem::remove_all(root_);
    }

    bool load() {
        if (!control_)
            control_ = std::make_unique<runtime::KernelControlProvider>(manager_, services_);
        return manager_.load_module({"local_ipc", {}, agentluo::encode_module_config({{"socket_path", path_}})}).ok();
    }

    void start_child() {
        int ready[2];
        ASSERT_EQ(::pipe2(ready, O_CLOEXEC), 0);
        child_ = ::fork();
        ASSERT_GE(child_, 0);
        if (child_ == 0) {
            ::close(ready[0]);
            EventBus events;
            ServiceRegistry services;
            ModuleManager manager(events, services, AGENTLUO_TEST_MODULE_DIR, agentluo::validate_contracts_abi);
            runtime::KernelControlProvider control(manager, services);
            char loaded = manager.load_module({"local_ipc", {}, agentluo::encode_module_config({{"socket_path", path_}})}) ? '1' : '0';
            const auto sent = ::write(ready[1], &loaded, 1);
            ::close(ready[1]);
            if (loaded != '1' || sent != 1)
                ::_exit(1);
            for (;;) {
                manager.tick_all(0);
                ::usleep(1000);
            }
        }
        ::close(ready[1]);
        char loaded{};
        const auto received = ::read(ready[0], &loaded, 1);
        ::close(ready[0]);
        ASSERT_EQ(received, 1);
        ASSERT_EQ(loaded, '1');
    }

    int connect_client() {
        const auto socket = ::socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
        if (socket < 0)
            throw std::runtime_error("test socket failed");
        sockaddr_un address{};
        address.sun_family = AF_UNIX;
        std::memcpy(address.sun_path, path_.c_str(), path_.size() + 1);
        if (::connect(socket, reinterpret_cast<sockaddr*>(&address), sizeof(address)) < 0) {
            ::close(socket);
            throw std::runtime_error("test connect failed");
        }
        return socket;
    }

    Json response(int socket, bool pump = true) {
        const auto deadline = std::chrono::steady_clock::now() + 2s;
        std::string wire;
        while (std::chrono::steady_clock::now() < deadline) {
            if (pump)
                manager_.tick_all(0);
            char byte;
            const auto count = ::recv(socket, &byte, 1, 0);
            if (count == 1) {
                if (byte == '\n')
                    return Json::parse(wire);
                wire += byte;
            } else if (count == 0)
                break;
            else if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)
                break;
            else
                std::this_thread::sleep_for(1ms);
        }
        throw std::runtime_error("IPC response missing");
    }

    Json rpc(const std::string& method, Json params = Json::object(), bool pump = true) {
        const auto socket = connect_client();
        struct Close {
            int socket;
            ~Close() { ::close(socket); }
        } close{socket};
        const auto wire = Json{{"id", 1}, {"method", method}, {"params", params}}.dump() + '\n';
        if (::send(socket, wire.data(), wire.size(), MSG_NOSIGNAL) != static_cast<ssize_t>(wire.size()))
            throw std::runtime_error("test send failed");
        return response(socket, pump);
    }

    void expect_connectable() {
        const auto socket = ::socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
        ASSERT_GE(socket, 0);
        sockaddr_un address{};
        address.sun_family = AF_UNIX;
        std::memcpy(address.sun_path, path_.c_str(), path_.size() + 1);
        const auto connected = ::connect(socket, reinterpret_cast<sockaddr*>(&address), sizeof(address));
        ::close(socket);
        EXPECT_EQ(connected, 0);
    }
};

TEST_F(LocalIpcLifecycle, OptionalControlAllowsSocketAndIndependentRpcWithoutProvider) {
    ASSERT_TRUE(manager_.load_module({"local_ipc", {}, agentluo::encode_module_config({{"socket_path", path_}})})) << manager_.last_error();
    EXPECT_FALSE(services_.find<IKernelControlService>());
    const auto modules = manager_.list_modules();
    ASSERT_EQ(modules.size(), 1u);
    ASSERT_EQ(modules.front().manifest.service_dependencies.size(), 1u);
    const auto& dependency = modules.front().manifest.service_dependencies.front();
    EXPECT_EQ(dependency.service_id, IKernelControlService::kServiceId);
    EXPECT_FALSE(dependency.required);
    for (const auto* method : {"module.list", "module.load", "module.unload", "module.reload", "module.swap"}) {
        const auto failed = rpc(method, {{"id", "sample"}, {"old_id", "sample"}, {"new_id", "other"}});
        EXPECT_EQ(failed["error"]["code"], "MODULE_OPERATION_FAILED");
        EXPECT_EQ(failed["error"]["message"], "kernel control unavailable");
    }
    EXPECT_TRUE(rpc("sensor.event", {{"kind", "touch"}, {"payload", Json::object()}}).at("ok").get<bool>());
    EXPECT_TRUE(rpc("live2d.set_expression", {{"expression", "smile"}}).at("ok").get<bool>());
}

TEST_F(LocalIpcLifecycle, ChildProcessRoutesRealRpcThroughKernelControl) {
    start_child();
    ASSERT_FALSE(HasFatalFailure());
    const auto listed = rpc("module.list", Json::object(), false);
    ASSERT_TRUE(listed.at("ok").get<bool>());
    EXPECT_EQ(listed["result"]["modules"][0]["id"], "local_ipc");
    EXPECT_EQ(rpc("module.unload", {{"id", "local_ipc"}}, false)["error"]["code"], "SELF_UNLOAD_FORBIDDEN");
}

class ProtectedRender final : public IModule {
  public:
    explicit ProtectedRender(bool render = true) : render_(render) {}
    ModuleManifest manifest() const override {
        ModuleManifest value{render_ ? "protected_render" : "ipc_backend"};
        if (render_) {
            value.provides_services = {{"agentluo.render_overlay.v1", 1}};
            value.optional_mods = {"ipc_backend"};
        }
        return value;
    }
    void init(ModuleContext&) override {}
    void start() override {}
    void stop() override {}
    void shutdown() override {}
  private:
    bool render_;
};

class IpcVersionedProvider final : public IModule {
  public:
    IpcVersionedProvider(std::string id, int version, std::shared_ptr<std::atomic<unsigned>> initialized)
        : id_(std::move(id)), version_(version), initialized_(std::move(initialized)) {}
    ModuleManifest manifest() const override {
        ModuleManifest value{id_};
        value.provides_services = {{"test." + id_ + ".v1", version_}};
        return value;
    }
    void init(ModuleContext&) override { ++*initialized_; }
    void start() override {}
    void stop() override {}
    void shutdown() override {}
  private:
    std::string id_;
    int version_;
    std::shared_ptr<std::atomic<unsigned>> initialized_;
};

TEST_F(LocalIpcLifecycle, ModuleListPreservesRealFactoryServiceVersions) {
    ASSERT_TRUE(load()) << manager_.last_error();
    auto initialized = std::make_shared<std::atomic<unsigned>>(0);
    for (const auto version : {2, 3}) {
        const auto id = "ipc_version_" + std::to_string(version);
        manager_.register_factory(id, [id, version, initialized] {
            return new IpcVersionedProvider(id, version, initialized);
        });
        ASSERT_TRUE(manager_.load_module({id}));
    }
    const auto listed = rpc("module.list");
    ASSERT_TRUE(listed.at("ok").get<bool>());
    unsigned found = 0;
    for (const auto& row : listed["result"]["modules"]) {
        if (row.at("id") == "ipc_version_2" || row.at("id") == "ipc_version_3") {
            const auto version = row.at("id") == "ipc_version_2" ? 2 : 3;
            const auto service_id = "test." + row.at("id").get<std::string>() + ".v1";
            EXPECT_EQ(row.at("provides"),
                      Json::array({{{"service_id", service_id}, {"interface_version", version}}}));
            ++found;
        }
    }
    EXPECT_EQ(found, 2u);
    EXPECT_EQ(initialized->load(), 2u);
}

TEST_F(LocalIpcLifecycle, RealProviderEnforcesIdentityProtectedTargetsAndPathPolicy) {
    ASSERT_TRUE(load()) << manager_.last_error();
    manager_.register_factory("ipc_backend", [] { return new ProtectedRender(false); });
    ASSERT_TRUE(manager_.load_module({"ipc_backend"}));
    manager_.register_factory("protected_render", [] { return new ProtectedRender; });
    ASSERT_TRUE(manager_.load_module({"protected_render"}));
    for (const auto* id : {"kernel", "host", "protected_render"}) {
        for (const auto* method : {"module.unload", "module.reload"})
            EXPECT_EQ(rpc(method, {{"id", id}})["error"]["code"], "MODULE_OPERATION_FAILED");
        EXPECT_EQ(rpc("module.swap", {{"old_id", id}, {"new_id", "other"}})["error"]["code"],
                  "MODULE_OPERATION_FAILED");
    }
    EXPECT_EQ(rpc("module.reload", {{"id", "ipc_backend"}})["error"]["code"], "MODULE_OPERATION_FAILED");
    EXPECT_EQ(rpc("module.swap", {{"old_id", "ipc_backend"}, {"new_id", "other"}})["error"]["code"],
              "MODULE_OPERATION_FAILED");
    EXPECT_EQ(rpc("module.unload", {{"id", "local_ipc"}})["error"]["code"], "SELF_UNLOAD_FORBIDDEN");
    EXPECT_EQ(rpc("module.reload", {{"id", "local_ipc"}})["error"]["code"], "SELF_RELOAD_FORBIDDEN");
    for (const auto& ids : {std::pair{"local_ipc", "other"}, std::pair{"other", "local_ipc"}})
        EXPECT_EQ(rpc("module.swap", {{"old_id", ids.first}, {"new_id", ids.second}})["error"]["code"],
                  "SELF_SWAP_FORBIDDEN");
    for (const auto& path : {std::string("../escape.so"), (root_ / "escape.so").string()}) {
        const auto denied = rpc("module.load", {{"id", "escape"}, {"path", path},
                                               {"config", {{"token", "not-in-response"}}}});
        EXPECT_EQ(denied["error"]["code"], "MODULE_OPERATION_FAILED");
        EXPECT_EQ(denied.dump().find("not-in-response"), std::string::npos);
    }
    EXPECT_EQ(rpc("module.load", {{"id", "../escape"}})["error"]["code"], "INVALID_PARAMS");
    EXPECT_EQ(rpc("module.load", {{"id", 1}})["error"]["code"], "INVALID_PARAMS");
    const auto audit = control_->audit();
    ASSERT_FALSE(audit.empty());
    bool denied = false, invalid_path = false;
    for (const auto& entry : audit) {
        EXPECT_EQ(entry.subject, "local_ipc");
        denied |= entry.code == KernelControlCode::Denied;
        invalid_path |= entry.code == KernelControlCode::InvalidPath;
    }
    EXPECT_TRUE(denied);
    EXPECT_TRUE(invalid_path);
}

TEST_F(LocalIpcLifecycle, KernelShutdownCompletesRetainedRpcAndFutureWithStopped) {
    ASSERT_TRUE(load()) << manager_.last_error();
    ModuleContext context(events_, services_, agentluo::ModuleConfig{}, manager_.owner_dispatcher(), RuntimePaths{});
    auto alive = std::make_shared<std::atomic<bool>>(true);
    RpcDispatcher dispatcher(context, alive);
    auto service = services_.find<IKernelControlService>();
    ResourceScope scope({"local_ipc", {}});
    auto future = service->list();
    auto retained = dispatcher.dispatch({{"id", 2}, {"method", "module.list"}});
    EXPECT_EQ(future.wait_for(0ms), std::future_status::timeout);
    control_->shutdown();
    ASSERT_EQ(future.wait_for(0ms), std::future_status::ready);
    EXPECT_EQ(future.get().code, KernelControlCode::Stopped);
    try {
        retained();
        FAIL() << "stopped provider returned RPC success";
    } catch (const RpcError& error) {
        EXPECT_EQ(error.code_, "IPC_STOPPED");
    }
    EXPECT_EQ(service->list().get().code, KernelControlCode::Stopped);
    EXPECT_TRUE(rpc("sensor.event", {{"kind", "touch"}, {"payload", Json::object()}}).at("ok").get<bool>());
    EXPECT_EQ(rpc("module.list")["error"]["message"], "kernel control unavailable");
}

TEST_F(LocalIpcLifecycle, FullOwnerQueueReturnsBoundedRpcErrorWithoutTick) {
    ASSERT_TRUE(load()) << manager_.last_error();
    for (std::size_t index = 0; index < OwnerDispatcher::kQueueCapacity; ++index)
        manager_.post([] {});
    const auto failed = rpc("module.list", Json::object(), false);
    EXPECT_EQ(failed["error"]["code"], "REQUEST_FAILED");
    const auto audit = control_->audit();
    ASSERT_FALSE(audit.empty());
    EXPECT_EQ(audit.back().subject, "local_ipc");
    EXPECT_EQ(audit.back().code, KernelControlCode::QueueFull);
    manager_.tick_all(0);
}

TEST_F(LocalIpcLifecycle, RealProviderExpiresAndCancelsFuturesWithoutOwnerExecution) {
    ASSERT_TRUE(load()) << manager_.last_error();
    auto service = services_.find<IKernelControlService>();
    ResourceScope scope({"local_ipc", {}});
    auto expired = service->list({1ms});
    ASSERT_EQ(expired.wait_for(1s), std::future_status::ready);
    EXPECT_EQ(expired.get().code, KernelControlCode::Expired);
    auto cancelled = service->list();
    manager_.unload_all();
    ASSERT_EQ(cancelled.wait_for(0ms), std::future_status::ready);
    EXPECT_EQ(cancelled.get().code, KernelControlCode::Cancelled);
    const auto audit = control_->audit();
    ASSERT_GE(audit.size(), 2u);
    EXPECT_EQ(audit[audit.size() - 2].subject, "local_ipc");
    EXPECT_EQ(audit[audit.size() - 2].code, KernelControlCode::Expired);
    EXPECT_EQ(audit.back().code, KernelControlCode::Cancelled);
}

TEST_F(LocalIpcLifecycle, StopDoesNotWaitForOwnerAndReleasesDsoAfterQueuedIdentityAndService) {
    ASSERT_TRUE(load()) << manager_.last_error();
    auto initialized = std::make_shared<std::atomic<unsigned>>(0);
    manager_.register_factory("ipc_cancel_target", [initialized] {
        return new IpcVersionedProvider("ipc_cancel_target", 2, initialized);
    });
    auto retained_service = services_.find<ILocalIpcService>();
    const auto socket = connect_client();
    struct Close {
        int socket;
        ~Close() { ::close(socket); }
    } close{socket};
    std::promise<void> submitted;
    auto enqueued = submitted.get_future();
    auto subscription = events_.subscribe<SensorEvent>([&](const auto& event) {
        if (event.kind == "submitted")
            submitted.set_value();
    });
    const std::string wire =
        "{\"id\":1,\"method\":\"module.load\",\"params\":{\"id\":\"ipc_cancel_target\"}}\n"
        "{\"id\":2,\"method\":\"sensor.event\",\"params\":{\"kind\":\"submitted\",\"payload\":{}}}\n";
    ASSERT_EQ(::send(socket, wire.data(), wire.size(), MSG_NOSIGNAL), static_cast<ssize_t>(wire.size()));
    // The subsequent event executes only after load submission returned. No owner tick runs here.
    ASSERT_EQ(enqueued.wait_for(2s), std::future_status::ready);
    EXPECT_TRUE(control_->audit().empty());
    EXPECT_EQ(initialized->load(), 0u);
    struct stat socket_status{};
    ASSERT_EQ(::lstat(path_.c_str(), &socket_status), 0);
    EXPECT_EQ(socket_status.st_mode & 0777, 0600);
    const auto started = std::chrono::steady_clock::now();
    ASSERT_TRUE(manager_.unload_module("local_ipc"));
    EXPECT_LT(std::chrono::steady_clock::now() - started, 2s);
    EXPECT_FALSE(std::filesystem::exists(path_));
    EXPECT_FALSE(services_.find<ILocalIpcService>());
    const auto stopped = response(socket, false);
    EXPECT_EQ(stopped.at("id"), 1);
    EXPECT_EQ(stopped["error"]["code"], "IPC_STOPPED");
    const auto second = response(socket, false);
    EXPECT_EQ(second.at("id"), 2);
    // The event has already executed; its reply may have completed before stop observed it.
    if (!second.at("ok").get<bool>())
        EXPECT_EQ(second["error"]["code"], "IPC_STOPPED");
    // Unload only IPC, then execute its retained owner task while the provider remains live.
    manager_.tick_all(0);
    EXPECT_EQ(initialized->load(), 0u);
    const auto modules = manager_.list_modules();
    EXPECT_TRUE(std::none_of(modules.begin(), modules.end(), [](const auto& module) {
        return module.manifest.id == "ipc_cancel_target";
    }));
    const auto audit = control_->audit();
    ASSERT_FALSE(audit.empty());
    EXPECT_EQ(audit.back().subject, "local_ipc");
    EXPECT_EQ(audit.back().module, "ipc_cancel_target");
    EXPECT_EQ(audit.back().code, KernelControlCode::Cancelled);
    const auto library = (std::filesystem::path(AGENTLUO_TEST_MODULE_DIR) / "libmod_local_ipc.so").string();
    auto* mapped = ::dlopen(library.c_str(), RTLD_NOW | RTLD_NOLOAD);
    EXPECT_NE(mapped, nullptr);
    if (mapped)
        ::dlclose(mapped);
    retained_service.reset();
    manager_.tick_all(0);
    mapped = ::dlopen(library.c_str(), RTLD_NOW | RTLD_NOLOAD);
    EXPECT_EQ(mapped, nullptr);
    if (mapped)
        ::dlclose(mapped);
}

TEST_F(LocalIpcLifecycle, RecoversAfterSigkillAndServesAtOriginalPath) {
    start_child();
    ASSERT_FALSE(HasFatalFailure());
    expect_connectable();
    stop_child();
    struct stat stale{};
    ASSERT_EQ(::lstat(path_.c_str(), &stale), 0);
    ASSERT_TRUE(S_ISSOCK(stale.st_mode));
    ASSERT_TRUE(load()) << manager_.last_error();
    EXPECT_TRUE(services_.find<ILocalIpcService>());
    expect_connectable();
    manager_.unload_all();
    EXPECT_FALSE(std::filesystem::exists(path_));
    // 同一锁文件继续复用，正常停机后可以再次启动。
    EXPECT_TRUE(std::filesystem::exists(path_ + ".lock"));
    ASSERT_TRUE(load()) << manager_.last_error();
    expect_connectable();
}

TEST_F(LocalIpcLifecycle, RefusesAnotherActiveProcessWithoutDeletingItsSocket) {
    start_child();
    ASSERT_FALSE(HasFatalFailure());
    struct stat before{}, after{};
    ASSERT_EQ(::lstat(path_.c_str(), &before), 0);
    EXPECT_FALSE(load());
    ASSERT_EQ(::lstat(path_.c_str(), &after), 0);
    EXPECT_EQ(before.st_ino, after.st_ino);
    EXPECT_EQ(before.st_dev, after.st_dev);
    expect_connectable();
}

TEST_F(LocalIpcLifecycle, RefusesActiveSocketWithoutLockFile) {
    const auto socket = ::socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    ASSERT_GE(socket, 0);
    sockaddr_un address{};
    address.sun_family = AF_UNIX;
    std::memcpy(address.sun_path, path_.c_str(), path_.size() + 1);
    const auto bound = ::bind(socket, reinterpret_cast<sockaddr*>(&address), sizeof(address));
    const auto listening = ::listen(socket, 4);
    if (bound == 0 && listening == 0) {
        EXPECT_FALSE(load());
        expect_connectable();
    }
    ::close(socket);
    ASSERT_EQ(bound, 0);
    ASSERT_EQ(listening, 0);
}

TEST_F(LocalIpcLifecycle, RefusesLiveSocketBeforeListen) {
    const auto socket = ::socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    ASSERT_GE(socket, 0);
    sockaddr_un address{};
    address.sun_family = AF_UNIX;
    std::memcpy(address.sun_path, path_.c_str(), path_.size() + 1);
    const auto bound = ::bind(socket, reinterpret_cast<sockaddr*>(&address), sizeof(address));
    if (bound == 0) {
        EXPECT_FALSE(load());
        const auto listening = ::listen(socket, 4);
        EXPECT_EQ(listening, 0);
        expect_connectable();
    }
    ::close(socket);
    ASSERT_EQ(bound, 0);
}

TEST_F(LocalIpcLifecycle, CanonicalParentKeepsProbeBindAndCleanupOnSamePath) {
    std::filesystem::create_directory(root_ / "real");
    std::filesystem::create_directory(root_ / "other");
    ASSERT_EQ(::symlink((root_ / "real").c_str(), (root_ / "other/link").c_str()), 0);
    UnixListener active;
    active.bind((root_ / "other/control.sock").string(), 4);
    const auto alternate = (root_ / "other/link/../control.sock").string();
    UnixListener through_alias;
    through_alias.bind(alternate, 4);
    EXPECT_TRUE(std::filesystem::exists(path_));
    EXPECT_TRUE(std::filesystem::exists(root_ / "other/control.sock"));
    through_alias.close();
    EXPECT_FALSE(std::filesystem::exists(path_));
    EXPECT_TRUE(std::filesystem::exists(root_ / "other/control.sock"));
    UnixListener contender;
    EXPECT_THROW(contender.bind((root_ / "other/control.sock").string(), 4), std::runtime_error);
}

TEST_F(LocalIpcLifecycle, NewDirectoriesAndLockKeepPrivateModeUnderUmask) {
    path_ = (root_ / "new/intermediate/control.sock").string();
    const auto previous = ::umask(0000);
    const auto loaded = load();
    ::umask(previous);
    ASSERT_TRUE(loaded) << manager_.last_error();
    for (const auto& directory : {root_ / "new", root_ / "new/intermediate"}) {
        struct stat status{};
        ASSERT_EQ(::stat(directory.c_str(), &status), 0);
        EXPECT_EQ(status.st_mode & 0777, 0700);
    }
    manager_.unload_all();
    ASSERT_EQ(::unlink((path_ + ".lock").c_str()), 0);
    const auto restricted = ::umask(0277);
    const auto reloaded = load();
    ::umask(restricted);
    ASSERT_TRUE(reloaded) << manager_.last_error();
    for (const auto& file : {path_, path_ + ".lock"}) {
        struct stat status{};
        ASSERT_EQ(::stat(file.c_str(), &status), 0);
        EXPECT_EQ(status.st_mode & 0777, 0600);
    }
    manager_.unload_all();
    ASSERT_TRUE(load()) << manager_.last_error();
}

TEST_F(LocalIpcLifecycle, UnsafeAncestorAndReplacementDirectoryAreRejected) {
    std::filesystem::create_directories(root_ / "unsafe/run");
    ASSERT_EQ(::chmod((root_ / "unsafe").c_str(), 0777), 0);
    path_ = (root_ / "unsafe/run/control.sock").string();
    EXPECT_FALSE(load());
    ASSERT_EQ(::chmod((root_ / "unsafe").c_str(), 0700), 0);
    ASSERT_TRUE(load()) << manager_.last_error();
    std::filesystem::rename(root_ / "unsafe/run", root_ / "unsafe/old");
    std::filesystem::create_directory(root_ / "unsafe/run");
    {
        std::ofstream replacement(path_);
        replacement << "preserve";
    }
    manager_.unload_all();
    EXPECT_TRUE(std::filesystem::is_regular_file(path_));
    EXPECT_TRUE(std::filesystem::exists(root_ / "unsafe/old/control.sock"));
}

TEST_F(LocalIpcLifecycle, PreservesRegularFileSymlinkAndForeignLock) {
    {
        std::ofstream file(path_);
        file << "keep me";
    }
    EXPECT_FALSE(load());
    std::ifstream file(path_);
    std::string contents;
    std::getline(file, contents);
    EXPECT_EQ(contents, "keep me");
    file.close();
    ASSERT_EQ(::unlink(path_.c_str()), 0);
    const auto target = root_ / "target";
    {
        std::ofstream output(target);
        output << "target";
    }
    ASSERT_EQ(::symlink(target.c_str(), path_.c_str()), 0);
    EXPECT_FALSE(load());
    EXPECT_TRUE(std::filesystem::is_symlink(path_));
    ASSERT_EQ(::unlink(path_.c_str()), 0);
    ASSERT_EQ(::unlink((path_ + ".lock").c_str()), 0);
    ASSERT_EQ(::symlink(target.c_str(), (path_ + ".lock").c_str()), 0);
    EXPECT_FALSE(load());
    EXPECT_TRUE(std::filesystem::is_symlink(path_ + ".lock"));
    EXPECT_TRUE(std::filesystem::exists(target));
}

TEST_F(LocalIpcLifecycle, StopPreservesReplacementFileAndSocket) {
    ASSERT_TRUE(load()) << manager_.last_error();
    ASSERT_EQ(::unlink(path_.c_str()), 0);
    {
        std::ofstream file(path_);
        file << "replacement";
    }
    manager_.unload_all();
    EXPECT_TRUE(std::filesystem::is_regular_file(path_));
    ASSERT_EQ(::unlink(path_.c_str()), 0);
    ASSERT_TRUE(load()) << manager_.last_error();
    ASSERT_EQ(::unlink(path_.c_str()), 0);
    const auto replacement = ::socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    ASSERT_GE(replacement, 0);
    sockaddr_un address{};
    address.sun_family = AF_UNIX;
    std::memcpy(address.sun_path, path_.c_str(), path_.size() + 1);
    const auto bound = ::bind(replacement, reinterpret_cast<sockaddr*>(&address), sizeof(address));
    manager_.unload_all();
    struct stat status{};
    EXPECT_EQ(::lstat(path_.c_str(), &status), 0);
    EXPECT_TRUE(S_ISSOCK(status.st_mode));
    ::close(replacement);
    EXPECT_EQ(bound, 0);
}

TEST_F(LocalIpcLifecycle, RejectsReplacedLockAndUnsafeDirectory) {
    UnixListener first;
    first.bind(path_, 4);
    ASSERT_EQ(::unlink((path_ + ".lock").c_str()), 0);
    {
        std::ofstream replacement(path_ + ".lock");
    }
    first.close();
    EXPECT_TRUE(std::filesystem::exists(path_));
    ASSERT_EQ(::chmod(root_.c_str(), 0777), 0);
    UnixListener unsafe;
    EXPECT_THROW(unsafe.bind(path_, 4), std::runtime_error);
    ASSERT_EQ(::chmod(root_.c_str(), 0700), 0);
}
} // 匿名命名空间
