/**
 * 依赖认证、聊天与远程业务模块，验证服务接口与服务器协议兼容性。
 */
#include <agentluo/support/module_config.hpp>
#include <agentluo/contracts/client_llm.hpp>
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/avatars.hpp>
#include <agentluo/contracts/base.hpp>
#include <agentluo/contracts/chat.hpp>
#include <agentluo/contracts/data_transfer.hpp>
#include <agentluo/contracts/preferences.hpp>
#include <agentluo/contracts/sync.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <future>
#include <stdexcept>
#include <string>
#include <vector>
#include <agentluo/support/http_client.hpp>
#include <agentluo/kernel/module_manager.hpp>
#include <agentluo/support/storage_utils.hpp>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <csignal>
#include <dlfcn.h>
#include <fcntl.h>
#include <gtest/gtest.h>
#include <iostream>
#include <map>
#include <mutex>
#include <sys/stat.h>
#include <sys/wait.h>
#include <thread>
#include <unistd.h>

namespace {
using namespace agentluo;
using namespace std::chrono_literals;
template <class P> bool eventually(P p, std::chrono::milliseconds timeout = 8000ms) {
    auto until = std::chrono::steady_clock::now() + timeout;
    do {
        if (p())
            return true;
        std::this_thread::sleep_for(10ms);
    } while (std::chrono::steady_clock::now() < until);
    return p();
}
template <class T> T result(std::future<T> f) {
    if (f.wait_for(15s) != std::future_status::ready)
        throw std::runtime_error("future timeout");
    return f.get();
}
std::vector<std::byte> bytes(const std::string& s) {
    auto p = reinterpret_cast<const std::byte*>(s.data());
    return {p, p + s.size()};
}
class ClientServices : public ::testing::Test {
  protected:
    std::filesystem::path root;
    std::string url;
    pid_t child{-1};
    EventBus bus;
    ServiceRegistry services;
    ModuleManager manager{bus, services, AGENTLUO_TEST_MODULE_DIR, agentluo::validate_contracts_abi};
    std::shared_ptr<IAuthService> auth;
    std::shared_ptr<ISyncService> sync;
    std::shared_ptr<IChatService> chat;
    std::shared_ptr<IPreferencesService> prefs;
    std::shared_ptr<IAvatarService> avatars;
    std::shared_ptr<IDataTransferService> transfer;
    std::shared_ptr<IClientLlmService> llm;
    Json health() {
        return http::request("GET", url + "/__mock/health").checked();
    }
    void control(Json j) {
        http::request("POST", url + "/__mock/control", j).checked();
    }
    Json avatar_config() {
        return {{"timeout_ms", 2000}, {"data_dir", (root / "avatars").string()}};
    }
    void expect_unmapped(const std::string& id) {
        manager.tick_all(0.001);
        auto path = (std::filesystem::path(AGENTLUO_TEST_MODULE_DIR) / ("libmod_" + id + ".so")).string();
        auto handle = ::dlopen(path.c_str(), RTLD_NOW | RTLD_NOLOAD);
        EXPECT_EQ(handle, nullptr) << id << " DSO remains mapped";
        if (handle)
            ::dlclose(handle);
    }
    void SetUp() override {
        auto pattern = (std::filesystem::temp_directory_path() / "agentluo-clientservices-XXXXXX").string();
        auto made = ::mkdtemp(pattern.data());
        ASSERT_NE(made, nullptr);
        root = made;
        auto ready = (root / "ready").string();
        child = ::fork();
        ASSERT_GE(child, 0);
        if (child == 0) {
            auto log = ::open((root / "mock.log").c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0600);
            if (log >= 0) {
                ::dup2(log, STDOUT_FILENO);
                ::dup2(log, STDERR_FILENO);
                ::close(log);
            }
            ::execl(AGENTLUO_TEST_PYTHON,
                    AGENTLUO_TEST_PYTHON,
                    AGENTLUO_TEST_MOCK,
                    "--host",
                    "127.0.0.1",
                    "--port",
                    "0",
                    "--ready-file",
                    ready.c_str(),
                    static_cast<char*>(nullptr));
            ::_exit(127);
        }
        ASSERT_TRUE(eventually([&] {
            int status{};
            if (::waitpid(child, &status, WNOHANG) == child) {
                child = -1;
                return true;
            }
            return std::filesystem::exists(ready);
        }));
        ASSERT_GT(child, 0) << storage::read(root / "mock.log");
        ASSERT_TRUE(std::filesystem::exists(ready));
        url = "http://127.0.0.1:" + storage::read(ready);
        ASSERT_TRUE(manager.load_module({"auth", {}, agentluo::encode_module_config({{"server_url", url}, {"data_dir", (root / "auth").string()}, {"timeout_ms", 2000}})}))
            << manager.last_error();
        auth = services.find<IAuthService>();
        ASSERT_TRUE(auth);
        result(auth->login(auth->server_url(), "dev", "password"));
        ASSERT_TRUE(manager.load_module({"preferences", {}, agentluo::encode_module_config({{"timeout_ms", 2000}})})) << manager.last_error();
        prefs = services.find<IPreferencesService>();
        ASSERT_TRUE(manager.load_module({"avatars", {}, agentluo::encode_module_config(avatar_config())})) << manager.last_error();
        avatars = services.find<IAvatarService>();
        ASSERT_TRUE(manager.load_module({"data_transfer", {}, agentluo::encode_module_config({{"timeout_ms", 4000}})})) << manager.last_error();
        transfer = services.find<IDataTransferService>();
        ASSERT_TRUE(manager.load_module({"client_llm", {}, agentluo::encode_module_config({{"timeout_ms", 5000}})})) << manager.last_error();
        llm = services.find<IClientLlmService>();
        ASSERT_TRUE(
            manager.load_module({"sync_sqlite", {}, agentluo::encode_module_config({{"timeout_ms", 2000}, {"data_dir", (root / "cache").string()}})}))
            << manager.last_error();
        sync = services.find<ISyncService>();
        result(sync->synchronize());
        ASSERT_TRUE(manager.load_module({"chat_ws", {}, agentluo::encode_module_config({{"ack_timeout_ms", 300}})})) << manager.last_error();
        chat = services.find<IChatService>();
        ASSERT_TRUE(eventually([&] {
            return chat->chat_ready();
        }));
    }
    void TearDown() override {
        // 先停止提供方，再停止其可选传输；释放所有别名句柄和 future。
        llm.reset();
        prefs.reset();
        avatars.reset();
        transfer.reset();
        chat.reset();
        sync.reset();
        auth.reset();
        manager.unload_all();
        manager.tick_all(0.001);
        if (child > 0) {
            ::kill(child, SIGTERM);
            int status{};
            while (::waitpid(child, &status, 0) < 0 && errno == EINTR) {
            }
            child = -1;
        }
        if (HasFailure() && std::filesystem::exists(root / "mock.log"))
            std::cerr << storage::read(root / "mock.log");
        if (!root.empty() && root.parent_path() == std::filesystem::temp_directory_path() &&
            root.filename().string().starts_with("agentluo-clientservices-"))
            std::filesystem::remove_all(root);
    }
    void configure(bool stream = true) {
        llm->configure_provider("chat", {url + "/mock_openai/v1", "mock-key", "mock-model", stream});
    }
    std::size_t done_count() {
        auto h = health();
        std::size_t n = 0;
        for (const auto& [id, r] : h.at("llm_requests").items())
            if (r.at("done").get<bool>())
                ++n;
        return n;
    }
};

TEST_F(ClientServices, PreferencesGuardValidationArbitraryKeysEventsAndForce) {
    std::atomic<int> updated{};
    auto sub = bus.subscribe<PreferencesUpdatedEvent>([&](const auto& e) {
        if (e.preferences.contains("relationship"))
            ++updated;
    });
    EXPECT_THROW(result(prefs->overwrite_preferences({{"relationship", "friend"}})), std::logic_error);
    EXPECT_EQ(health().at("requests").value("/preference/overwrite", 0), 0);
    auto initial = result(prefs->fetch_preferences());
    EXPECT_TRUE(initial.is_object());
    EXPECT_THROW(result(prefs->overwrite_preferences({{"relationship", 42}})), std::invalid_argument);
    Json values = {{"relationship", "friend"},
                   {"speaking_style", "gentle"},
                   {"#sym:personality_text", "curious"},
                   {"custom_context", Json::array({"one", "two"})},
                   {"future_key", {{"x", 1}}}};
    result(prefs->overwrite_preferences(values));
    EXPECT_EQ(result(prefs->fetch_preferences()), values);
    EXPECT_EQ(updated, 1);
    ASSERT_TRUE(manager.unload_module("preferences"));
    EXPECT_FALSE(services.find<IPreferencesService>());
    EXPECT_THROW(prefs->fetch_preferences(), std::runtime_error);
    prefs.reset();
    expect_unmapped("preferences");
    ASSERT_TRUE(manager.load_module({"preferences"}));
    prefs = services.find<IPreferencesService>();
    EXPECT_THROW(result(prefs->overwrite_preferences(values)), std::logic_error);
    result(prefs->overwrite_preferences(values, true));
    EXPECT_EQ(updated, 2);
    EXPECT_FALSE(manager.unload_module("auth"));
}

TEST_F(ClientServices, AvatarsConditionalGetSyncTokenFallbackPersistenceAndBounds) {
    std::atomic<int> updated{};
    auto sub = bus.subscribe<AvatarsUpdatedEvent>([&](const auto&) {
        ++updated;
    });
    auto first = result(avatars->sync_avatars(false));
    EXPECT_FALSE(first.not_modified);
    ASSERT_FALSE(first.revision.empty());
    auto same = result(avatars->sync_avatars(false));
    EXPECT_TRUE(same.not_modified);
    EXPECT_EQ(same.revision, first.revision);
    EXPECT_EQ(health().at("avatar_304"), 1);
    control({{"avatar_sync_rejections", 1}});
    auto fallback = result(avatars->sync_avatars(true));
    EXPECT_FALSE(fallback.not_modified);
    EXPECT_EQ(health().at("avatar_sync_rejections_remaining"), 0);
    control({{"avatar_sync_rejections", 1}, {"avatar_sync_rejection_status", 403}});
    EXPECT_TRUE(result(avatars->sync_avatars(false)).not_modified);
    EXPECT_EQ(health().at("avatar_sync_rejections_remaining"), 0);
    EXPECT_THROW(result(avatars->upload_avatar("other", nullptr)), std::invalid_argument);
    EXPECT_THROW(result(avatars->upload_avatar("user", std::string(2796237, 'x'))), std::length_error);
    auto avatar = result(avatars->upload_avatar("user", "data:image/png;base64,iVBORw=="));
    EXPECT_NE(avatar.revision, first.revision);
    EXPECT_FALSE(avatar.user.is_null());
    auto reset = result(avatars->upload_avatar("agent", nullptr));
    EXPECT_TRUE(reset.agent.is_null());
    EXPECT_EQ(updated, 2);
    std::filesystem::path saved;
    for (auto& entry : std::filesystem::directory_iterator(root / "avatars"))
        if (entry.path().extension() == ".json")
            saved = entry.path();
    ASSERT_FALSE(saved.empty());
    struct stat status{};
    ASSERT_EQ(::stat(saved.c_str(), &status), 0);
    EXPECT_EQ(status.st_mode & 0777, 0600);
    avatars.reset();
    ASSERT_TRUE(manager.unload_module("avatars"));
    expect_unmapped("avatars");
    ASSERT_TRUE(manager.load_module({"avatars", {}, agentluo::encode_module_config(avatar_config())}));
    avatars = services.find<IAvatarService>();
    control({{"avatar_sync_rejections", 1}});
    auto restored = result(avatars->sync_avatars(false));
    EXPECT_TRUE(restored.not_modified);
    EXPECT_EQ(restored.user, avatar.user);
    EXPECT_EQ(health().at("avatar_sync_rejections_remaining"), 0);
}

TEST_F(ClientServices, AvatarAccountSwitchRejectsResponseAtCommitBarrier) {
    avatars.reset();
    ASSERT_TRUE(manager.unload_module("avatars"));
    auto config = avatar_config();
    config["timeout_ms"] = 15000;
    ASSERT_TRUE(manager.load_module({"avatars", {}, agentluo::encode_module_config(config)}));
    avatars = services.find<IAvatarService>();
    // 独立代理服务只在头像响应提交前阻塞，不改共享 Mock 或其他测试的控制面。
    const auto proxy_root = root / "avatar-barrier";
    std::filesystem::create_directories(proxy_root);
    const std::string script = R"PY(
import http.server, pathlib, sys, time, urllib.request, urllib.error
root, target = pathlib.Path(sys.argv[1]), sys.argv[2]
class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def handle_request(self):
        data = self.rfile.read(int(self.headers.get('Content-Length', '0')))
        headers = {k:v for k,v in self.headers.items() if k.lower() not in ('host', 'connection', 'content-length')}
        request = urllib.request.Request(target + self.path, data=data if self.command != 'GET' else None,
                                         headers=headers, method=self.command)
        try:
            response = urllib.request.urlopen(request, timeout=5)
        except urllib.error.HTTPError as error:
            response = error
        body = response.read()
        if self.path.startswith('/avatars') and (root/'armed').exists():
            (root/'armed').unlink()
            (root/'entered').write_text('ready')
            deadline = time.monotonic() + 10
            while not (root/'release').exists() and time.monotonic() < deadline:
                time.sleep(0.005)
        self.send_response(response.status)
        for key, value in response.headers.items():
            if key.lower() not in ('connection', 'transfer-encoding', 'content-length'):
                self.send_header(key, value)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    do_GET = handle_request
    do_POST = handle_request
    do_PUT = handle_request
server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
(root/'port').write_text(str(server.server_port))
server.serve_forever()
)PY";
    const auto proxy = ::fork();
    ASSERT_GE(proxy, 0);
    if (proxy == 0) {
        ::execl(AGENTLUO_TEST_PYTHON,
                AGENTLUO_TEST_PYTHON,
                "-c",
                script.c_str(),
                proxy_root.c_str(),
                url.c_str(),
                static_cast<char*>(nullptr));
        ::_exit(127);
    }
    struct ProxyCleanup {
        pid_t pid;
        ~ProxyCleanup() {
            ::kill(pid, SIGTERM);
            int status{};
            while (::waitpid(pid, &status, 0) < 0 && errno == EINTR) {
            }
        }
    } cleanup{proxy};
    ASSERT_TRUE(eventually([&] {
        return std::filesystem::exists(proxy_root / "port");
    }));
    const auto proxy_url = "http://127.0.0.1:" + storage::read(proxy_root / "port");
    result(auth->login(proxy_url, "dev", "password"));
    result(avatars->sync_avatars(true));
    std::atomic<int> updated{};
    auto subscription = bus.subscribe<AvatarsUpdatedEvent>([&](const auto&) {
        ++updated;
    });
    for (const bool upload : {false, true}) {
        result(auth->login(proxy_url, "dev", "password"));
        result(avatars->sync_avatars(true));
        std::map<std::filesystem::path, std::string> before;
        for (const auto& entry : std::filesystem::directory_iterator(root / "avatars"))
            before.emplace(entry.path(), storage::read(entry.path()));
        std::filesystem::remove(proxy_root / "entered");
        std::filesystem::remove(proxy_root / "release");
        storage::atomic_write(proxy_root / "armed", "hold");
        auto pending =
            upload ? avatars->upload_avatar("user", "data:image/png;base64,iVBORw==") : avatars->sync_avatars(true);
        ASSERT_TRUE(eventually([&] {
            return std::filesystem::exists(proxy_root / "entered");
        }));
        result(auth->login(proxy_url, "account-b", "password"));
        storage::atomic_write(proxy_root / "release", "continue");
        ASSERT_EQ(pending.wait_for(5s), std::future_status::ready);
        try {
            pending.get();
            FAIL() << "previous account avatar response was accepted";
        } catch (const std::runtime_error& error) {
            EXPECT_STREQ(error.what(), "authentication identity changed");
        }
        EXPECT_EQ(updated.load(), 0);
        for (const auto& [path, bytes] : before)
            EXPECT_EQ(storage::read(path), bytes);
        const auto account_b = result(avatars->sync_avatars(true));
        EXPECT_TRUE(account_b.user.is_null());
        EXPECT_TRUE(account_b.agent.is_null());
    }
}

TEST_F(ClientServices, TransferPreviewCommitBackupStreamingResetBusyAndSoftDependencies) {
    auto output = (root / "export.zip").string();
    result(transfer->export_data("all", "zip", output));
    EXPECT_EQ(storage::read(output).substr(0, 2), "PK");
    EXPECT_THROW(result(transfer->export_data("invalid", "zip", output)), std::invalid_argument);
    EXPECT_THROW(result(transfer->preview_import("generic", "chat", "luotianyi", {})), std::invalid_argument);
    auto preview = result(transfer->preview_import(
        "generic",
        "chat",
        "luotianyi",
        bytes(R"([{"role":"user","content":"first line"},{"role":"assistant","content":"second line"}])")));
    EXPECT_FALSE(preview.preview_id.empty());
    EXPECT_TRUE(preview.warnings.is_array());
    EXPECT_EQ(preview.counts.at("conversations"), 2);
    EXPECT_THROW(result(transfer->commit_import(preview.preview_id, "replace", false, false)), std::invalid_argument);
    auto before = health().at("requests").value("/history/state", 0);
    auto committed = result(transfer->commit_import(preview.preview_id, "merge", false, true));
    EXPECT_TRUE(committed.at("success"));
    EXPECT_TRUE(committed.at("committed"));
    EXPECT_TRUE(committed.at("backup_id").is_null());
    EXPECT_GT(health().at("requests").value("/history/state", 0), before);
    EXPECT_EQ(result(sync->fetch_page(1000, 50)).items.size(), 2);
    auto failed = result(
        transfer->preview_import("generic", "chat", "luotianyi", bytes(R"([{"role":"user","content":"rollback"}])")));
    control({{"commit_fail", true}});
    before = health().at("requests").value("/history/state", 0);
    auto receipt = result(transfer->commit_import(failed.preview_id, "replace", true, false));
    EXPECT_FALSE(receipt.at("success"));
    EXPECT_EQ(health().at("requests").value("/history/state", 0), before);
    control({{"commit_fail", false}});
    storage::atomic_write(root / "existing", "keep");
    EXPECT_THROW(result(transfer->download_backup("missing", (root / "existing").string())), ProtocolError);
    EXPECT_EQ(storage::read(root / "existing"), "keep");
    control({{"reset_busy", true}});
    try {
        result(transfer->reset_user_data());
        FAIL() << "409 busy expected";
    } catch (const ProtocolError& e) {
        EXPECT_EQ(e.status, 409);
        EXPECT_EQ(e.code, "USER_INTERACTION_BUSY");
    }
    EXPECT_EQ(result(sync->fetch_page(1000, 50)).items.size(), 2);
    control({{"reset_busy", false}});
    std::atomic<int> resets{};
    auto sub = bus.subscribe<CacheResetEvent>([&](const auto&) {
        ++resets;
    });
    result(transfer->reset_user_data());
    EXPECT_EQ(resets, 1);
    EXPECT_TRUE(result(sync->fetch_page(1000, 50)).items.empty());
    auto second = result(
        transfer->preview_import("auto", "chat", "luotianyi", bytes(R"([{"role":"user","content":"restored"}])")));
    auto replaced = result(transfer->commit_import(second.preview_id, "replace", true, false));
    EXPECT_EQ(result(sync->fetch_page(1000, 50)).items.size(), 1);
    auto backup = (root / "backup.zip").string();
    result(transfer->download_backup(replaced.at("backup_id"), backup));
    EXPECT_EQ(storage::read(backup).substr(0, 2), "PK");
    EXPECT_EQ(result(transfer->commit_import(second.preview_id, "replace", true, false)), replaced);
    EXPECT_EQ(result(sync->fetch_page(1000, 50)).items.size(), 1);
    chat.reset();
    ASSERT_TRUE(manager.unload_module("chat_ws"));
    sync.reset();
    ASSERT_TRUE(manager.unload_module("sync_sqlite"));
    result(transfer->reset_user_data());
    result(transfer->export_data("memory", "txt", (root / "memory.txt").string()));
}

TEST_F(ClientServices, LlmSseNonstreamImageProviderFailureCancellationAndHotPlug) {
    auto types = result(llm->fetch_model_types());
    ASSERT_GE(types.size(), 2);
    EXPECT_EQ(types[0].id, "chat");
    EXPECT_EQ(types[1].model_kind, "vlm");
    EXPECT_TRUE(llm->enabled_types().empty());
    configure();
    EXPECT_EQ(llm->enabled_types(), std::vector<std::string>{"chat"});
    std::atomic<int> requests{}, cancels{}, committed{};
    auto a = bus.subscribe<ClientLlmRequestEvent>([&](const auto&) {
        ++requests;
    });
    auto b = bus.subscribe<ClientLlmCancelEvent>([&](const auto&) {
        ++cancels;
    });
    auto c = bus.subscribe<ChatMessageReceivedEvent>([&](const auto& e) {
        if (e.message.role == "assistant" && e.message.chat_index > 0 && e.message.text == "offline mock reply")
            ++committed;
    });
    result(chat->send_text("delegate SSE"));
    ASSERT_TRUE(eventually([&] {
        return done_count() == 1 && committed == 1;
    }));
    auto h = health();
    EXPECT_TRUE(h.at("llm_modes").back().at("stream"));
    EXPECT_EQ(h.at("llm_modes").back().at("types"), Json::array({"chat"}));
    std::string content;
    std::size_t sequence = 0;
    for (const auto& r : h.at("llm_responses")) {
        EXPECT_EQ(r.at("sequence"), sequence++);
        if (!r.at("done").get<bool>())
            content += r.at("delta").get<std::string>();
        else
            EXPECT_EQ(r.at("content").get<std::string>(), content);
    }
    EXPECT_EQ(content, "offline mock reply");
    configure(false);
    result(chat->send_image(bytes("image"), "image/png"));
    ASSERT_TRUE(eventually([&] {
        return done_count() == 2;
    }));
    control({{"openai_status", 503}});
    result(chat->send_text("provider error"));
    ASSERT_TRUE(eventually([&] {
        return done_count() == 3;
    }));
    EXPECT_EQ(health().at("llm_responses").back().at("error"), "CLIENT_LLM_ERROR");
    control({{"openai_status", 200}, {"openai_delay", 1.0}, {"llm_cancel_after_delta", true}});
    configure();
    result(chat->send_text("cancel this request"));
    ASSERT_TRUE(eventually([&] {
        return cancels == 1 && done_count() == 4;
    }));
    EXPECT_EQ(health().at("llm_responses").back().at("error"), "CANCELLED");
    ASSERT_TRUE(eventually([&] {
        return health().at("openai_active") == 0;
    }));
    EXPECT_GE(health().at("openai_cancelled"), 1);
    EXPECT_EQ(requests, 4);
    llm.reset();
    ASSERT_TRUE(manager.unload_module("client_llm"));
    EXPECT_FALSE(services.find<IClientLlmService>());
    expect_unmapped("client_llm");
    result(chat->send_text("server model after unload"));
    ASSERT_TRUE(eventually([&] {
        return health().at("llm_modes").back().at("types").empty();
    }));
    EXPECT_EQ(requests, 4);
    ASSERT_TRUE(manager.load_module({"client_llm"}));
    llm = services.find<IClientLlmService>();
    EXPECT_TRUE(llm->enabled_types().empty());
}

TEST_F(ClientServices, UnloadDuringActiveLlmAndFullDsoCleanup) {
    configure();
    control({{"openai_delay", 1.0}});
    result(chat->send_text("unload during HTTP"));
    ASSERT_TRUE(eventually([&] {
        return health().at("openai_active") == 1;
    }));
    auto started = std::chrono::steady_clock::now();
    ASSERT_TRUE(manager.unload_module("client_llm"));
    EXPECT_LT(std::chrono::steady_clock::now() - started, 3s);
    EXPECT_TRUE(llm->enabled_types().empty());
    EXPECT_THROW(configure(), std::runtime_error);
    llm.reset();
    expect_unmapped("client_llm");
    prefs.reset();
    avatars.reset();
    transfer.reset();
    chat.reset();
    sync.reset();
    auth.reset();
    manager.unload_all();
    EXPECT_TRUE(manager.list_modules().empty());
    EXPECT_FALSE(services.find<IPreferencesService>());
    EXPECT_FALSE(services.find<IAvatarService>());
    EXPECT_FALSE(services.find<IDataTransferService>());
    EXPECT_FALSE(services.find<IClientLlmService>());
    EXPECT_FALSE(services.find<IChatService>());
    EXPECT_FALSE(services.find<ISyncService>());
    EXPECT_FALSE(services.find<IAuthService>());
    for (const auto& id : {"preferences", "avatars", "data_transfer", "client_llm", "chat_ws", "sync_sqlite", "auth"})
        expect_unmapped(id);
}

TEST_F(ClientServices, ChatHotUnloadCancelsProviderWithoutPinningTransport) {
    configure();
    control({{"openai_delay", 0.5}});
    result(chat->send_text("old transport"));
    ASSERT_TRUE(eventually([&] {
        return health().at("openai_active") == 1;
    }));
    chat.reset();
    ASSERT_TRUE(manager.unload_module("chat_ws"));
    EXPECT_TRUE(services.find<IClientLlmService>());
    expect_unmapped("chat_ws");
    ASSERT_TRUE(eventually([&] {
        return health().at("openai_active") == 0;
    }));
    ASSERT_TRUE(manager.load_module({"chat_ws", {}, agentluo::encode_module_config({{"ack_timeout_ms", 300}})}));
    chat = services.find<IChatService>();
    ASSERT_TRUE(eventually([&] {
        return chat->chat_ready();
    }));
    control({{"openai_delay", 0.01}});
    result(chat->send_text("new transport"));
    ASSERT_TRUE(eventually([&] {
        return done_count() == 1;
    }));
    EXPECT_EQ(health().at("llm_responses").back().at("content"), "offline mock reply");
}
}
