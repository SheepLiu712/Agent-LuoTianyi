/**
 * 依赖认证、同步与动态模块测试夹具，验证模块 ABI、凭据、历史覆盖和待处理请求契约。
 */
#include <agentluo/support/module_config.hpp>
#include <agentluo/contracts/message.hpp>
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/base.hpp>
#include <agentluo/contracts/dynamics.hpp>
#include <agentluo/contracts/sync.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <cstdint>
#include <future>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#include <agentluo/support/http_client.hpp>
#include <agentluo/kernel/module_manager.hpp>
#include <agentluo/support/storage_utils.hpp>
#include <barrier>
#include <chrono>
#include <csignal>
#include <filesystem>
#include <fstream>
#include <gtest/gtest.h>
#include <iostream>
#include <sqlite3.h>
#include <sys/wait.h>
#include <thread>
#include <unistd.h>

namespace {
using namespace agentluo;
using namespace std::chrono_literals;
class AuthSyncDynamics : public ::testing::Test {
  protected:
    std::filesystem::path root;
    std::string url;
    pid_t child{-1};
    EventBus bus;
    ServiceRegistry services;
    ModuleManager manager{bus, services, AGENTLUO_TEST_MODULE_DIR, agentluo::validate_contracts_abi};
    std::shared_ptr<IAuthService> auth;
    std::shared_ptr<ISyncService> sync;
    std::shared_ptr<IDynamicsService> dynamics;
    Json auth_config() const {
        return {{"server_url", url}, {"data_dir", (root / "auth").string()}, {"timeout_ms", 2000}};
    }
    Json sync_config() const {
        return {{"data_dir", (root / "cache").string()}, {"limit_mib", 64}, {"timeout_ms", 100}};
    }
    Json control(const std::string& path, Json body = Json::object()) {
        return http::request("POST", url + "/__mock/" + path, body).checked();
    }
    std::int64_t requests(const std::string& path) {
        return http::request("GET", url + "/__mock/health").checked().at("requests").value(path, std::int64_t{});
    }
    void SetUp() override {
        std::string pattern = (std::filesystem::temp_directory_path() / "agentluo-authsyncdynamics-XXXXXX").string();
        char* made = ::mkdtemp(pattern.data());
        ASSERT_NE(made, nullptr);
        root = made;
        const auto ready = (root / "ready").string();
        child = ::fork();
        ASSERT_GE(child, 0);
        if (child == 0) {
            int log = ::open((root / "mock.log").c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0600);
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
        for (int i = 0; i < 200 && !std::filesystem::exists(ready); ++i) {
            int status{};
            if (::waitpid(child, &status, WNOHANG) == child) {
                child = -1;
                FAIL() << "mock exited: " << storage::read(root / "mock.log");
            }
            std::this_thread::sleep_for(25ms);
        }
        ASSERT_TRUE(std::filesystem::exists(ready)) << "mock startup timeout";
        url = "http://127.0.0.1:" + storage::read(ready);
        ASSERT_TRUE(http::request("GET", url + "/__mock/health").checked().at("ok"));
        ASSERT_TRUE(manager.load_module({"auth", {}, agentluo::encode_module_config(auth_config())})) << manager.last_error();
        auth = services.find<IAuthService>();
        ASSERT_TRUE(auth);
    }
    void TearDown() override {
        manager.unload_all();
        dynamics.reset();
        sync.reset();
        auth.reset();
        if (child > 0) {
            ::kill(child, SIGTERM);
            int status{};
            while (::waitpid(child, &status, 0) < 0 && errno == EINTR) {
            }
            child = -1;
        }
        if (HasFailure() && std::filesystem::exists(root / "mock.log"))
            std::cerr << storage::read(root / "mock.log");
        // root 是 mkdtemp 直接返回的绝对路径，绝非用户路径。
        if (!root.empty() && root.parent_path() == std::filesystem::temp_directory_path() &&
            root.filename().string().starts_with("agentluo-authsyncdynamics-"))
            std::filesystem::remove_all(root);
    }
    Json registration() const {
        return {{"username", "alice"}, {"password", "authsyncdynamics-password"}, {"invite_code", "invite-alice"},
                {"agreement_version", ""}, {"accepted", false}};
    }
    void login() {
        auth->register_account(registration()).get();
        auth->login(url, "alice", "authsyncdynamics-password").get();
    }
    void load_dependents() {
        ASSERT_TRUE(manager.load_module({"sync_sqlite", {}, agentluo::encode_module_config(sync_config())})) << manager.last_error();
        sync = services.find<ISyncService>();
        ASSERT_TRUE(sync);
        ASSERT_TRUE(manager.load_module({"dynamics"})) << manager.last_error();
        dynamics = services.find<IDynamicsService>();
        ASSERT_TRUE(dynamics);
    }
    Json seed(int count, bool sparse = false) {
        return control("seed_history", {{"username", "alice"}, {"count", count}, {"sparse", sparse}});
    }
    std::filesystem::path database() {
        for (const auto& item : std::filesystem::recursive_directory_iterator(root / "cache"))
            if (item.path().filename() == "cache.db")
                return item.path();
        throw std::runtime_error("database not found");
    }
    std::vector<std::pair<std::int64_t, std::int64_t>> coverage() {
        sqlite3* raw{};
        if (sqlite3_open_v2(database().c_str(), &raw, SQLITE_OPEN_READONLY, nullptr) != SQLITE_OK)
            throw std::runtime_error("inspect database failed");
        std::unique_ptr<sqlite3, decltype(&sqlite3_close)> db(raw, sqlite3_close);
        sqlite3_stmt* statement{};
        if (sqlite3_prepare_v2(raw, "SELECT lo,hi FROM coverage ORDER BY lo", -1, &statement, nullptr) != SQLITE_OK)
            throw std::runtime_error("inspect coverage failed");
        std::unique_ptr<sqlite3_stmt, decltype(&sqlite3_finalize)> held(statement, sqlite3_finalize);
        std::vector<std::pair<std::int64_t, std::int64_t>> rows;
        int rc{};
        while ((rc = sqlite3_step(statement)) == SQLITE_ROW)
            rows.emplace_back(sqlite3_column_int64(statement, 0), sqlite3_column_int64(statement, 1));
        if (rc != SQLITE_DONE)
            throw std::runtime_error("coverage read failed");
        return rows;
    }
};

TEST_F(AuthSyncDynamics, AuthAgreementEncryptedReloadSingleFlightRotationAndReset) {
    control("control", {{"register_decrypt_failures", 1}});
    EXPECT_EQ(auth->register_account(registration()).get().at("user_id"),
              "alice");
    EXPECT_EQ(requests("/auth/register"), 2);
    EXPECT_EQ(requests("/auth/public_key"), 2);
    control("require_agreement", {{"required", true}});
    EXPECT_TRUE(auth->get_agreement_policy().get().at("require_acceptance"));
    auto document = auth->agreement().get();
    EXPECT_FALSE(document.version.empty());
    try {
        auth->login(url, "alice", "authsyncdynamics-password").get();
        FAIL() << "agreement gate missing";
    } catch (const ProtocolError& error) {
        EXPECT_EQ(error.status, 403);
        EXPECT_EQ(error.code, "AGREEMENT_REQUIRED");
        EXPECT_EQ(error.agreement_version, document.version);
    }
    auth->accept_agreement(
            {{"accepted", true},
             {"agreement_version", document.version},
             {"credential", {{"kind", "password"}, {"username", "alice"}, {"password", "authsyncdynamics-password"}}}})
        .get();
    EXPECT_THROW(auth->login(auth->server_url(), "alice", "wrong-password").get(), ProtocolError);
    auto first = auth->login(url, "alice", "authsyncdynamics-password").get();
    EXPECT_FALSE(first.message_token.empty());
    auto encrypted = storage::read(root / "auth/credentials.enc");
    EXPECT_EQ(encrypted.substr(0, 4), "ALC1");
    EXPECT_EQ(encrypted.find(first.login_token), std::string::npos);
    EXPECT_EQ(encrypted.find("authsyncdynamics-password"), std::string::npos);
    EXPECT_EQ(encrypted.find(url), std::string::npos);
    struct stat st{};
    ASSERT_EQ(::stat((root / "auth/credentials.enc").c_str(), &st), 0);
    EXPECT_EQ(st.st_mode & 0777, 0600);
    EXPECT_TRUE(manager.unload_module("auth"));
    auth.reset();
    ASSERT_TRUE(manager.load_module({"auth", {}, agentluo::encode_module_config(auth_config())})) << manager.last_error();
    auth = services.find<IAuthService>();
    auto reloaded = auth->refresh_message_token().get();
    EXPECT_NE(reloaded.login_token, first.login_token);
    EXPECT_EQ(http::request("GET", url + "/history/state?character_id=luotianyi", nullptr, first.message_token).status,
              401);
    EXPECT_EQ(
        http::request("POST", url + "/auth/auto_login", {{"username", "alice"}, {"token", first.login_token}}).status,
        401);
    control("require_agreement", {{"required", true}, {"version", "terms-v2"}});
    try {
        auth->refresh_message_token().get();
        FAIL() << "auto-login agreement gate missing";
    } catch (const ProtocolError& error) {
        EXPECT_EQ(error.status, 403);
        EXPECT_EQ(error.agreement_version, "terms-v2");
    }
    auth->accept_agreement(
            {{"accepted", true},
             {"agreement_version", "terms-v2"},
             {"credential", {{"kind", "auto_login"}, {"username", "alice"}, {"token", reloaded.login_token}}}})
        .get();
    const auto before = requests("/auth/auto_login");
    std::barrier gate(12);
    std::vector<std::future<AuthTokens>> concurrent;
    for (int i = 0; i < 12; ++i)
        concurrent.push_back(std::async(std::launch::async, [&, old = reloaded.message_token] {
            gate.arrive_and_wait();
            return auth->refresh_message_token(old).get();
        }));
    auto rotated = concurrent.front().get();
    for (std::size_t i = 1; i < concurrent.size(); ++i)
        EXPECT_EQ(concurrent[i].get().login_token, rotated.login_token);
    EXPECT_EQ(requests("/auth/auto_login"), before + 1);
    EXPECT_NE(rotated.login_token, reloaded.login_token);
    EXPECT_EQ(auth->refresh_message_token(reloaded.message_token).get().login_token, rotated.login_token);
    EXPECT_EQ(requests("/auth/auto_login"), before + 1);
    EXPECT_EQ(
        http::request("GET", url + "/history/state?character_id=luotianyi", nullptr, reloaded.message_token).status,
        401);
    EXPECT_EQ(
        http::request("GET", url + "/history/state?character_id=luotianyi", nullptr, rotated.message_token).status,
        200);
    auth->reset_account({{"invite_code", "invite-alice"}, {"new_username", "alice-reset"}, {"new_password", "new-password"}}).get();
    EXPECT_EQ(
        http::request("POST", url + "/auth/auto_login", {{"username", "alice"}, {"token", rotated.login_token}}).status,
        401);
    EXPECT_EQ(auth->login(auth->server_url(), "alice-reset", "new-password").get().user_id, "alice-reset");
    auth->logout();
    EXPECT_FALSE(std::filesystem::exists(root / "auth/credentials.enc"));
    EXPECT_FALSE(auth->tokens());
}

TEST_F(AuthSyncDynamics, CredentialsRejectTampering) {
    login();
    ASSERT_TRUE(manager.unload_module("auth"));
    auth.reset();
    auto bytes = storage::read(root / "auth/credentials.enc");
    bytes.back() ^= 1;
    storage::atomic_write(root / "auth/credentials.enc", bytes);
    EXPECT_FALSE(manager.load_module({"auth", {}, agentluo::encode_module_config(auth_config())}));
    EXPECT_FALSE(services.find<IAuthService>());
}

TEST_F(AuthSyncDynamics, SyncCoverageSparseHistoryOfflineEpochMediaOutboxAndReopen) {
    login();
    load_dependents();
    ASSERT_TRUE(sync);
    auto seeded = seed(120);
    const auto epoch = seeded.at("history_epoch").get<std::string>();
    sync->synchronize().get();
    auto tail = sync->fetch_page(120, 10).get();
    ASSERT_EQ(tail.items.size(), 10u);
    EXPECT_EQ(tail.items.front().chat_index, 111);
    auto head = sync->fetch_page(10, 10).get();
    ASSERT_EQ(head.items.size(), 10u);
    auto ranges = coverage();
    ASSERT_EQ(ranges.size(), 2u);
    EXPECT_EQ(ranges[0], (std::pair<std::int64_t, std::int64_t>{0, 10}));
    EXPECT_EQ(ranges[1], (std::pair<std::int64_t, std::int64_t>{110, 120}));
    auto calls = requests("/history");
    auto all = sync->fetch_page(120, 120).get();
    ASSERT_EQ(all.items.size(), 120u);
    EXPECT_EQ(requests("/history"), calls + 2);
    ranges = coverage();
    ASSERT_EQ(ranges.size(), 1u);
    EXPECT_EQ(ranges[0], (std::pair<std::int64_t, std::int64_t>{0, 120}));
    auto history_calls = requests("/history"), state_calls = requests("/history/state");
    EXPECT_EQ(sync->fetch_page(120, 120).get().items.size(), 120u);
    EXPECT_EQ(requests("/history"), history_calls);
    EXPECT_EQ(requests("/history/state"), state_calls);
    auto sparse = seed(10, true);
    sync->synchronize().get();
    auto sparse_page = sync->fetch_page(140, 15).get();
    ASSERT_EQ(sparse_page.items.size(), 15u);
    EXPECT_EQ(sparse_page.items.back().chat_index, 140);
    EXPECT_EQ(sparse_page.items.front().chat_index, 116);
    ChatMessageItem committed;
    committed.uuid = "assistant-local";
    committed.chat_index = 141;
    committed.text = "live";
    committed.data = {{"source", "assistant"}};
    sync->apply_committed_message(epoch, 141, committed).get();
    history_calls = requests("/history");
    EXPECT_EQ(sync->fetch_page(141, 1).get().items.at(0).uuid, "assistant-local");
    EXPECT_EQ(requests("/history"), history_calls);
    const std::vector<std::byte> bytes(600, std::byte{0x5a});
    auto protected_file = sync->store_media("assistant-local", "assistant_tts", bytes, "wav").get();
    ASSERT_FALSE(protected_file.empty());
    auto a = sync->store_media("a", "image", bytes, "png").get();
    auto b = sync->store_media("b", "user_audio", bytes, "m4a").get();
    EXPECT_TRUE(std::filesystem::exists(a));
    EXPECT_TRUE(std::filesystem::exists(b));
    EXPECT_TRUE(std::filesystem::exists(protected_file));
    EXPECT_EQ(sync->get_media_path("assistant-local", "assistant_tts").get(), protected_file);
    const std::vector<std::byte> small(300, std::byte{0x2a});
    auto c = sync->store_media("c", "image", small, "png").get();
    EXPECT_EQ(sync->get_media_path("b", "user_audio").get(), b); // 访问 b，使 c 成为 LRU 淘汰对象。
    auto d = sync->store_media("d", "image", small, "png").get();
    EXPECT_TRUE(std::filesystem::exists(c));
    EXPECT_TRUE(std::filesystem::exists(b));
    EXPECT_TRUE(std::filesystem::exists(d));
    EXPECT_TRUE(std::filesystem::exists(protected_file));
    // 总磁盘配额包含 DB/WAL/SHM 和受保护 TTS，因此配额为零时淘汰所有
    // 未保护媒体，即使其载荷总量很小也不例外。
    auto stats = sync->cache_stats().get();
    EXPECT_GT(stats.database_bytes, 0u);
    EXPECT_GE(stats.total_bytes, stats.database_bytes + stats.assistant_tts.bytes);
    sync->set_cache_quota_mib(0).get();
    EXPECT_FALSE(std::filesystem::exists(a));
    EXPECT_FALSE(std::filesystem::exists(b));
    EXPECT_FALSE(std::filesystem::exists(c));
    EXPECT_FALSE(std::filesystem::exists(d));
    EXPECT_TRUE(std::filesystem::exists(protected_file));
    sync->set_cache_quota_mib(64).get();
    control("seed_media", {{"uuid", "remote"}, {"data", "AAECAw=="}, {"mime", "audio/wav"}});
    auto remote = sync->fetch_media_if_needed("remote", "user_audio").get();
    ASSERT_FALSE(remote.empty());
    EXPECT_EQ(storage::read(remote), std::string("\0\1\2\3", 4));
    auto downloads = requests("/media/messages/remote/user_audio");
    EXPECT_EQ(sync->fetch_media_if_needed("remote", "user_audio").get(), remote);
    EXPECT_EQ(requests("/media/messages/remote/user_audio"), downloads);
    sync->put_pending({"req", epoch, {{"type", "user_text"}, {"payload", {{"text", "hello"}}}}, nullptr}).get();
    sync->confirm_pending("req", {{"message_uuid", "receipt"}, {"index", 142}}).get();
    sync->put_pending({"req", epoch, {{"type", "user_text"}, {"payload", {{"text", "hello"}}}}, nullptr}).get();
    EXPECT_THROW(sync->put_pending({"req", epoch, {{"different", true}}, nullptr}).get(), std::invalid_argument);
    EXPECT_EQ(sync->list_pending().get().at(0).receipt.at("message_uuid"), "receipt");
    ASSERT_TRUE(manager.unload_module("sync_sqlite"));
    sync.reset();
    ASSERT_TRUE(manager.load_module({"sync_sqlite", {}, agentluo::encode_module_config(sync_config())})) << manager.last_error();
    sync = services.find<ISyncService>();
    history_calls = requests("/history");
    EXPECT_EQ(sync->fetch_page(120, 120).get().items.size(), 120u);
    EXPECT_EQ(requests("/history"), history_calls);
    EXPECT_EQ(sync->list_pending().get().size(), 1u);
    // 缺失区间 (141,142] 必须超时并返回已缓存消息，绝不能将缺口标记为已覆盖。
    ChatMessageItem late;
    late.uuid = "late";
    late.chat_index = 143;
    sync->apply_committed_message(epoch, 143, late).get();
    control("control", {{"history_delay", 0.3}});
    auto offline = sync->fetch_page(143, 4).get();
    EXPECT_FALSE(offline.items.empty());
    EXPECT_FALSE(offline.covered_range.at("complete").get<bool>());
    control("control", {{"history_delay", 0.0}});
    int resets{};
    auto sub = bus.subscribe<CacheResetEvent>([&](const auto& event) {
        EXPECT_EQ(event.old_epoch, epoch);
        ++resets;
    });
    control("trigger_epoch_reset");
    auto fresh = seed(3);
    // 旧的未覆盖窗口迫使 /history 使用过期 epoch，随后 409 -> summary -> rebuild。
    auto rebuilt = sync->fetch_page(143, 10).get();
    ASSERT_EQ(rebuilt.items.size(), 3u);
    EXPECT_EQ(rebuilt.history_epoch, fresh.at("history_epoch").get<std::string>());
    EXPECT_EQ(resets, 1);
    EXPECT_EQ(rebuilt.items.front().chat_index, 1);
    EXPECT_TRUE(std::filesystem::exists(protected_file));
    EXPECT_FALSE(std::filesystem::exists(b));
    EXPECT_TRUE(sync->get_media_path("assistant-local", "assistant_tts").get().empty());
    EXPECT_EQ(sync->list_pending().get().size(), 1u);
    sync->remove_pending("req").get();
    EXPECT_TRUE(sync->list_pending().get().empty());
    EXPECT_FALSE(manager.unload_module("auth"));
    ASSERT_TRUE(manager.unload_module("dynamics"));
    ASSERT_TRUE(manager.unload_module("sync_sqlite"));
    ASSERT_TRUE(manager.unload_module("auth"));
    EXPECT_FALSE(services.find<IAuthService>());
    EXPECT_FALSE(services.find<ISyncService>());
    EXPECT_FALSE(services.find<IDynamicsService>());
    // 持有的服务引用保持代码存活，但已停止的工作线程会拒绝后续调用。
    EXPECT_THROW(sync->fetch_page(3, 3), std::runtime_error);
    dynamics.reset();
    sync.reset();
    auth.reset();
}

TEST_F(AuthSyncDynamics, DynamicsPaginationCommentsUnreadAndHotUnload) {
    login();
    load_dependents();
    ASSERT_TRUE(dynamics);
    const auto first = dynamics->create_dynamic("first").get();
    const auto second = dynamics->create_dynamic("second").get();
    dynamics->create_dynamic("third").get();
    auto page = dynamics->list_dynamics(2).get();
    ASSERT_EQ(page.at("items").size(), 2u);
    EXPECT_TRUE(page.at("has_more"));
    auto next = dynamics->list_dynamics(2, page.at("next_cursor").get<std::string>()).get();
    ASSERT_EQ(next.at("items").size(), 1u);
    EXPECT_EQ(next.at("items").at(0).at("id").get<std::string>(), first.id);
    EXPECT_FALSE(next.at("has_more"));
    auto parent = dynamics->create_comment(second.id, "parent").get();
    auto reply = dynamics->create_comment(second.id, "reply", parent.id).get();
    EXPECT_EQ(reply.data.at("parent_comment_id").get<std::string>(), parent.id);
    auto comments = dynamics->list_comments(second.id, 1).get();
    ASSERT_EQ(comments.at("items").size(), 1u);
    EXPECT_TRUE(comments.at("has_more"));
    auto older = dynamics->list_comments(second.id, 1, comments.at("next_cursor").get<std::string>()).get();
    EXPECT_EQ(older.at("items").at(0).at("id").get<std::string>(), parent.id);
    int events{};
    auto sub = bus.subscribe<DynamicsUnreadEvent>([&](const auto&) {
        ++events;
    });
    EXPECT_TRUE(dynamics->get_unread().get().has_unread);
    EXPECT_EQ(events, 1);
    dynamics->mark_read().get();
    EXPECT_FALSE(dynamics->get_unread().get().has_unread);
    EXPECT_EQ(events, 2);
    // 三条请求体令牌路由都必须拒绝 login_token。
    const auto token = auth->tokens().value();
    for (const auto& path :
         {std::string("/dynamics"), "/dynamics/" + second.id + "/comments", std::string("/dynamics/read")})
        EXPECT_EQ(
            http::request("POST", url + path, {{"username", "alice"}, {"token", token.login_token}, {"content", "bad"}})
                .status,
            401);
    auto pending = dynamics->list_dynamics(2); // stop 必须在卸载前排空此操作。
    ASSERT_TRUE(manager.unload_module("dynamics"));
    EXPECT_EQ(pending.get().at("items").size(), 2u);
    ASSERT_TRUE(manager.unload_module("sync_sqlite"));
    ASSERT_TRUE(manager.unload_module("auth"));
    dynamics.reset();
    sync.reset();
    auth.reset();
}
}
