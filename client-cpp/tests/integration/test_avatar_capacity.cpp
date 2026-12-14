/**
 * Linux 独立容量回归。编译本实现，不链接 mod_avatars，避免重复工厂符号。
 * 建议链接 agentluo_kernel、CURL::libcurl、GTest::gtest_main，CTest TIMEOUT 60。
 */
#include <agentluo/contracts/avatars.hpp>
#include <agentluo/contracts/base.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <cstdint>
#include <future>
#include <optional>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#include "auth/test_auth.hpp"
#include "mod_avatars/module.cpp"
#include <agentluo/support/storage_utils.hpp>
#include <arpa/inet.h>
#include <array>
#include <cerrno>
#include <gtest/gtest.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <unistd.h>

namespace {
using namespace agentluo;
using namespace agentluo::avatars_detail;
using namespace std::chrono_literals;

Json document() {
    return {{"revision", "1"}, {"user", nullptr}, {"agent", nullptr}, {"sync_token", "sync"}};
}

// 无 Python/IXWebSocket 依赖，连接 close 后逐项响应；请求体只计数、不保留。
struct Reply {
    std::string body;
    std::string status{"200 OK"};
    std::string headers;
};
class Server {
    int listener_{-1};
    unsigned short port_{};
    std::atomic<bool> stopping_{};
    std::thread worker_;
    static bool send_all(int socket, std::string_view bytes) {
        while (!bytes.empty()) {
            const auto sent = ::send(socket, bytes.data(), bytes.size(), MSG_NOSIGNAL);
            if (sent < 0 && errno == EINTR)
                continue;
            if (sent <= 0)
                return false;
            bytes.remove_prefix(static_cast<std::size_t>(sent));
        }
        return true;
    }
    static bool receive(int socket) {
        std::array<char, 4096> bytes;
        std::string header;
        std::size_t received{}, expected{};
        bool headers_done{};
        for (;;) {
            const auto count = ::recv(socket, bytes.data(), bytes.size(), 0);
            if (count < 0 && errno == EINTR)
                continue;
            if (count <= 0)
                return false;
            if (!headers_done) {
                header.append(bytes.data(), static_cast<std::size_t>(count));
                const auto end = header.find("\r\n\r\n");
                if (end == header.npos) {
                    if (header.size() > 65536)
                        return false;
                    continue;
                }
                const auto length = header.find("Content-Length: ");
                if (length < end)
                    expected = std::stoull(header.substr(length + 16));
                received = header.size() - end - 4;
                headers_done = true;
                header.clear();
            } else {
                received += static_cast<std::size_t>(count);
            }
            if (received >= expected)
                return true;
        }
    }

  public:
    std::atomic<unsigned> requests{};
    explicit Server(std::vector<Reply> replies) {
        listener_ = ::socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
        if (listener_ < 0)
            throw std::runtime_error("avatar test socket");
        sockaddr_in address{};
        address.sin_family = AF_INET;
        address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (::bind(listener_, reinterpret_cast<sockaddr*>(&address), sizeof(address)) || ::listen(listener_, 4)) {
            ::close(listener_);
            throw std::runtime_error("avatar test listen");
        }
        socklen_t size = sizeof(address);
        if (::getsockname(listener_, reinterpret_cast<sockaddr*>(&address), &size)) {
            ::close(listener_);
            throw std::runtime_error("avatar test port");
        }
        port_ = ntohs(address.sin_port);
        worker_ = std::thread([this, replies = std::move(replies)] {
            for (const auto& reply : replies) {
                pollfd ready{listener_, POLLIN, 0};
                int status;
                do {
                    status = ::poll(&ready, 1, 5000);
                } while (status < 0 && errno == EINTR && !stopping_);
                if (status <= 0 || stopping_)
                    return;
                const int socket = ::accept(listener_, nullptr, nullptr);
                if (socket < 0)
                    return;
                const timeval timeout{2, 0};
                ::setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
                ::setsockopt(socket, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
                if (receive(socket)) {
                    ++requests;
                    send_all(socket,
                             "HTTP/1.1 " + reply.status + "\r\nConnection: close\r\nContent-Length: " +
                                 std::to_string(reply.body.size()) + "\r\n" + reply.headers + "\r\n");
                    send_all(socket, reply.body);
                }
                ::shutdown(socket, SHUT_RDWR);
                ::close(socket);
            }
        });
    }
    ~Server() {
        stopping_ = true;
        ::shutdown(listener_, SHUT_RDWR);
        worker_.join();
        ::close(listener_);
    }
    std::string url() const {
        return "http://127.0.0.1:" + std::to_string(port_);
    }
};

class AvatarCapacity : public ::testing::Test {
  protected:
    std::filesystem::path root_;
    std::optional<std::string> previous_no_proxy_;
    void SetUp() override {
        if (const auto value = std::getenv("no_proxy"))
            previous_no_proxy_ = value;
        ::setenv("no_proxy", "127.0.0.1", 1);
        auto pattern = (std::filesystem::temp_directory_path() / "avatar-capacity-XXXXXX").string();
        const auto directory = ::mkdtemp(pattern.data());
        ASSERT_NE(directory, nullptr);
        root_ = directory;
    }
    void TearDown() override {
        if (previous_no_proxy_)
            ::setenv("no_proxy", previous_no_proxy_->c_str(), 1);
        else
            ::unsetenv("no_proxy");
        if (!root_.empty())
            std::filesystem::remove_all(root_);
    }
    std::filesystem::path cache(const std::string& identity) {
        std::uint64_t hash = kIdentityHashOffset;
        for (unsigned char character : identity) {
            hash ^= character;
            hash *= kIdentityHashPrime;
        }
        return root_ / (std::to_string(hash) + ".avatars.json");
    }
};

TEST_F(AvatarCapacity, KeepsNullDataUriAndObjectsAndMaximumBothSides) {
    auto body = document();
    body["user"] = {{"url", "https://example.test/avatar"}, {"meta", {{"width", 64}}}};
    const auto object = body["user"];
    EXPECT_EQ(avatar_snapshot(parse(body.dump())).user, object);
    EXPECT_TRUE(avatar_snapshot(document()).agent.is_null());
    const auto image = "data:image/png;base64," + std::string(kMaximumImageUriCharacters - 22, 'x');
    ASSERT_EQ(image.size(), kMaximumImageUriCharacters);
    body["user"] = image;
    body["agent"] = image;
    auto parsed = parse(body.dump());
    auto result = avatar_snapshot(std::move(parsed));
    EXPECT_EQ(result.user, image);
    EXPECT_EQ(result.agent, image);
    EXPECT_LE(result.user.get_ref<const std::string&>().capacity(), kMaximumImageUriCharacters);
    EXPECT_NO_THROW(upload_bytes("user", result.user));
    Budget budget;
    EXPECT_NO_THROW(
        budget.acquire(upload_bytes("user", result.user) + 4 * kMetadataBytes));
    const auto path = root_ / "maximum.json";
    write_cache(path, body);
    auto restored = avatar_snapshot(read_cache(path));
    EXPECT_EQ(restored.user, image);
    EXPECT_EQ(restored.agent, image);
}

TEST_F(AvatarCapacity, RejectsDeepWideAndOversizedDocumentsBeforeDom) {
    std::string deep(10000, '[');
    deep += '0';
    deep.append(10000, ']');
    EXPECT_THROW(parse(deep), http::CapacityError);
    std::string wide = "[0";
    for (std::size_t index = 0; index < kNodes; ++index)
        wide += ",0";
    wide += ']';
    EXPECT_THROW(parse(wide), http::CapacityError);
    EXPECT_THROW(parse("{\"" + std::string(kKeyBytes + 1, 'k') + "\":0}"),
                 http::CapacityError);
    EXPECT_THROW(parse(std::string(kMaximumAvatarResponseBytes + 1, ' ')), http::CapacityError);
    EXPECT_THROW(parse("{broken"), std::runtime_error);
}

TEST_F(AvatarCapacity, ChecksFieldsAndRetainedCapacityWithoutCopying) {
    for (const auto& [field, limit] :
         std::vector<std::pair<std::string, std::size_t>>{{"revision", kRevisionBytes},
                                                          {"sync_token", kTokenBytes},
                                                          {"identity", kIdentityBytes},
                                                          {"user", kMaximumImageUriCharacters},
                                                          {"agent", kMaximumImageUriCharacters}}) {
        auto body = document();
        body[field] = std::string(limit + 1, 'x');
        EXPECT_THROW(avatar_snapshot(std::move(body)), http::CapacityError) << field;
        body = document();
        body[field] = "short";
        body[field].get_ref<std::string&>().reserve(limit + 1);
        EXPECT_THROW(avatar_snapshot(std::move(body)), http::CapacityError) << field;
    }
    for (const Json invalid : {Json(true), Json(7), Json::array({1})}) {
        auto body = document();
        body["user"] = invalid;
        EXPECT_THROW(avatar_snapshot(std::move(body)), std::invalid_argument);
    }
    for (const auto text : {"bad\rrevision", "bad\nrevision", "bad\"revision"}) {
        auto body = document();
        body["revision"] = text;
        EXPECT_THROW(avatar_snapshot(std::move(body)), std::runtime_error);
    }
    auto body = document();
    body["user"] = {{"extra", Json::array()}};
    body["user"]["extra"].get_ref<Json::array_t&>().reserve(kMaximumAvatarResponseBytes / sizeof(Json));
    EXPECT_THROW(avatar_snapshot(std::move(body)), http::CapacityError);
    body = document();
    body["sync_token"] = "bad\r\ntoken";
    EXPECT_THROW(avatar_snapshot(std::move(body)), std::runtime_error);
    body = document();
    body["revision"] = 7;
    EXPECT_THROW(avatar_snapshot(std::move(body)), Json::type_error);
    body = document();
    body.erase("agent");
    EXPECT_THROW(avatar_snapshot(std::move(body)), Json::out_of_range);
}

TEST_F(AvatarCapacity, AdmissionIncludesActiveWorkAndCompletedFutureOwners) {
    Budget budget;
    auto active = budget.acquire(0);
    EXPECT_THROW(budget.acquire(0), http::CapacityError);
    auto future_owner = active;
    active->shrink(kMaximumAvatarResponseBytes);
    active.reset();
    std::vector<std::shared_ptr<Budget::Lease>> completed;
    for (int index = 0; index < 3; ++index) {
        auto next = budget.acquire(0);
        next->shrink(kMaximumAvatarResponseBytes);
        completed.push_back(std::move(next));
    }
    EXPECT_THROW(budget.acquire(0), http::CapacityError);
    future_owner.reset();
    EXPECT_NO_THROW(budget.acquire(0));
    EXPECT_THROW(budget.acquire(kTotalWorkingBytes), http::CapacityError);
}

TEST_F(AvatarCapacity, RejectsUploadBeforeAuthOrQueueAndAccountsForEscaping) {
    EventBus events;
    Avatars service({}, {}, events, {{"data_dir", root_.string()}});
    Json retained = "x";
    retained.get_ref<std::string&>().reserve(kMaximumImageUriCharacters + 1);
    EXPECT_THROW(service.upload_avatar("user", std::move(retained)).get(), http::CapacityError);
    EXPECT_THROW(service.upload_avatar("user", Json::object()).get(), std::invalid_argument);
    EXPECT_THROW(service.upload_avatar("other", nullptr).get(), std::invalid_argument);
    // size 合法，但控制字符的 JSON 转义工作集不能塞进低内存准入额度。
    EXPECT_THROW(service.upload_avatar("user", std::string(kMaximumImageUriCharacters, '\1')).get(),
                 http::CapacityError);
    service.stop();
    EXPECT_THROW(service.sync_avatars(true).get(), std::runtime_error);
}

TEST_F(AvatarCapacity, IdentityAndAuthenticationCaptureAreBoundedBeforeQueue) {
    auth_session::Snapshot snapshot;
    snapshot.server = "http://localhost";
    snapshot.tokens = {"login", "message", "user"};
    EXPECT_NO_THROW(check_session(snapshot));
    snapshot.tokens.user_id = std::string(kIdentityBytes, 'x');
    EXPECT_THROW(check_session(snapshot), http::CapacityError);
    snapshot.tokens.user_id = "short";
    snapshot.tokens.user_id.reserve(kIdentityBytes + 1);
    EXPECT_THROW(check_session(snapshot), http::CapacityError);
    auto session = std::make_shared<auth_session::State>();
    auto auth = std::make_shared<auth_session::TestAuth>("http://127.0.0.1:1", session);
    auth->select(std::string(kIdentityBytes + 1, 'x'));
    EventBus events;
    Avatars service(auth, session, events, {{"data_dir", root_.string()}});
    EXPECT_THROW(service.sync_avatars(true).get(), http::CapacityError);
    EXPECT_THROW(service.upload_avatar("user", nullptr).get(), http::CapacityError);
    EXPECT_TRUE(std::filesystem::is_empty(root_));
    service.stop();
}

TEST_F(AvatarCapacity, RejectedFutureKeepsModuleResidentUntilReleased) {
    auto library = std::make_shared<int>(1);
    std::weak_ptr<int> lifetime = library;
    EventBus events;
    std::unique_ptr<Avatars> service;
    {
        ResourceScope scope({"avatars", library});
        service = std::make_unique<Avatars>(nullptr, nullptr, events, Json{{"data_dir", root_.string()}});
    }
    auto future = service->upload_avatar("other", nullptr);
    service->stop();
    service.reset();
    library.reset();
    EXPECT_FALSE(lifetime.expired());
    EXPECT_THROW(future.get(), std::invalid_argument);
    future = {};
    EXPECT_TRUE(lifetime.expired());
}

TEST_F(AvatarCapacity, HostileCacheIsRejectedOnEveryAttemptBeforeNetworkAndIsPreserved) {
    auto session = std::make_shared<auth_session::State>();
    auto auth = std::make_shared<auth_session::TestAuth>("http://127.0.0.1:1", session);
    auth->select("account-a");
    EventBus events;
    Avatars service(auth, session, events, {{"data_dir", root_.string()}});
    const auto path = cache(auth->server_url() + "\naccount-a");
    const auto hostile = "{\"user\":" + std::string(1000, '[') + '0' + std::string(1000, ']') + '}';
    storage::atomic_write(path, hostile);
    for (int attempt = 0; attempt < 2; ++attempt) {
        EXPECT_THROW(service.sync_avatars(true).get(), http::CapacityError);
        EXPECT_EQ(storage::read(path), hostile);
    }
    storage::atomic_write(path, " ");
    std::filesystem::resize_file(path, kMaximumAvatarResponseBytes + 1);
    EXPECT_THROW(service.sync_avatars(true).get(), http::CapacityError);
    service.stop();
}

TEST_F(AvatarCapacity, InvalidRemoteUploadAnd304TokenNeverCommitOrPublish) {
    auto good = document();
    good["user"] = {{"url", "https://example.test/avatar"}};
    auto bad = good;
    bad["agent"] = {{"child", std::string(kMaximumImageUriCharacters + 1, 'x')}};
    Server server(
        {{good.dump()},
         {bad.dump()},
         {{}, "304 Not Modified", "x-avatar-token: " + std::string(kTokenBytes + 1, 'x') + "\r\n"},
         {{}, "304 Not Modified", "x-avatar-token: rotated\r\n"}});
    auto session = std::make_shared<auth_session::State>();
    auto auth = std::make_shared<auth_session::TestAuth>(server.url(), session);
    auth->select("account-a");
    EventBus events;
    unsigned updated{};
    auto subscription = events.subscribe<AvatarsUpdatedEvent>([&](const auto&) {
        ++updated;
    });
    Avatars service(auth, session, events, {{"data_dir", root_.string()}, {"timeout_ms", 2000}});
    EXPECT_EQ(service.sync_avatars(true).get().user, good["user"]);
    const auto path = cache(server.url() + "\naccount-a");
    const auto before = storage::read(path);
    EXPECT_THROW(service.upload_avatar("agent", nullptr).get(), http::CapacityError);
    EXPECT_EQ(storage::read(path), before);
    EXPECT_EQ(updated, 0u);
    EXPECT_THROW(service.sync_avatars(false).get(), http::CapacityError);
    EXPECT_EQ(storage::read(path), before);
    const auto restored = service.sync_avatars(false).get();
    EXPECT_TRUE(restored.not_modified);
    EXPECT_EQ(restored.user, good["user"]);
    EXPECT_EQ(Json::parse(storage::read(path)).at("sync_token"), "rotated");
    EXPECT_EQ(server.requests.load(), 4u);
    service.stop();
}

TEST_F(AvatarCapacity, CompletedServiceFuturesKeepAdmissionUntilConsumed) {
    Server server({{document().dump()},
                   {{}, "304 Not Modified"},
                   {{}, "304 Not Modified"},
                   {{}, "304 Not Modified"},
                   {{}, "304 Not Modified"}});
    auto session = std::make_shared<auth_session::State>();
    auto auth = std::make_shared<auth_session::TestAuth>(server.url(), session);
    auth->select("account-a");
    EventBus events;
    Avatars service(auth, session, events, {{"data_dir", root_.string()}, {"timeout_ms", 2000}});
    std::vector<std::future<AvatarSnapshot>> completed;
    for (int index = 0; index < 4; ++index) {
        completed.push_back(service.sync_avatars(false));
        ASSERT_EQ(completed.back().wait_for(3s), std::future_status::ready);
    }
    EXPECT_THROW(service.sync_avatars(false).get(), http::CapacityError);
    EXPECT_EQ(server.requests.load(), 4u);
    completed.front().get();
    EXPECT_TRUE(service.sync_avatars(false).get().not_modified);
    EXPECT_EQ(server.requests.load(), 5u);
    service.stop();
}

TEST_F(AvatarCapacity, CacheSerializationIsStreamingAndAtomicallyBounded) {
    const auto path = root_ / "stream.json";
    storage::atomic_write(path, "old");
    EXPECT_THROW(write_cache(path, Json(std::string(kMaximumImageUriCharacters, '\1'))), http::CapacityError);
    EXPECT_EQ(storage::read(path), "old");
}

TEST_F(AvatarCapacity, CacheRestoresObjectsAndUploadWithoutTokenRetainsRotation) {
    auto initial = document();
    initial["user"] = {{"url", "https://example.test/avatar"}};
    initial["sync_token"] = "cached-sync";
    auto uploaded = initial;
    uploaded["revision"] = "2";
    uploaded["agent"] = "data:image/png;base64,eA==";
    uploaded.erase("sync_token");
    Server server({{{}, "304 Not Modified"}, {uploaded.dump()}});
    auto session = std::make_shared<auth_session::State>();
    auto auth = std::make_shared<auth_session::TestAuth>(server.url(), session);
    auth->select("account-a");
    initial["identity"] = server.url() + "\naccount-a";
    const auto path = cache(initial.at("identity").get<std::string>());
    storage::atomic_write(path, initial.dump());
    EventBus events;
    unsigned updated{};
    auto subscription = events.subscribe<AvatarsUpdatedEvent>([&](const auto& event) {
        EXPECT_EQ(event.avatars.agent, uploaded["agent"]);
        ++updated;
    });
    Avatars service(auth, session, events, {{"data_dir", root_.string()}, {"timeout_ms", 2000}});
    const auto loaded = service.sync_avatars(false).get();
    EXPECT_TRUE(loaded.not_modified);
    EXPECT_EQ(loaded.user, initial["user"]);
    EXPECT_EQ(service.upload_avatar("agent", uploaded["agent"]).get().revision, "2");
    EXPECT_EQ(updated, 1u);
    EXPECT_EQ(Json::parse(storage::read(path)).at("sync_token"), "cached-sync");
    service.stop();
}

TEST_F(AvatarCapacity, EveryRemoteParsePathIsBoundedAndSyncFallbackKeepsProtocol) {
    const std::string hostile = "{\"detail\":" + std::string(1000, '[') + '0' + std::string(1000, ']') + '}';
    Server server({{document().dump()},
                   {hostile},
                   {hostile, "500 Error"},
                   {{"{\"detail\":\"expired\"}"}, "403 Forbidden"},
                   {{}, "304 Not Modified", "x-avatar-token: new-sync\r\n"},
                   {{"{\"detail\":\"denied\"}"}, "409 Conflict"}});
    auto session = std::make_shared<auth_session::State>();
    auto auth = std::make_shared<auth_session::TestAuth>(server.url(), session);
    auth->select("account-a");
    EventBus events;
    Avatars service(auth, session, events, {{"data_dir", root_.string()}, {"timeout_ms", 2000}});
    service.sync_avatars(true).get();
    const auto path = cache(server.url() + "\naccount-a");
    const auto before = storage::read(path);
    EXPECT_THROW(service.sync_avatars(true).get(), http::CapacityError);
    EXPECT_THROW(service.upload_avatar("user", nullptr).get(), http::CapacityError);
    EXPECT_EQ(storage::read(path), before);
    EXPECT_TRUE(service.sync_avatars(false).get().not_modified);
    EXPECT_EQ(Json::parse(storage::read(path)).at("sync_token"), "new-sync");
    try {
        service.upload_avatar("user", nullptr).get();
        FAIL() << "expected protocol error";
    } catch (const ProtocolError& error) {
        EXPECT_EQ(error.status, 409);
        EXPECT_EQ(error.body.at("detail"), "denied");
    }
    EXPECT_EQ(server.requests.load(), 6u);
    service.stop();
}

TEST_F(AvatarCapacity, DiskIdentityLimitEvictsOldestAndProtectsCurrentEvenOnTies) {
    const auto current = root_ / "0.avatars.json";
    const auto timestamp = std::filesystem::file_time_type::clock::now() - 1h;
    for (std::size_t index = 0; index <= avatars_detail::kIdentityFiles; ++index) {
        const auto path = root_ / (std::to_string(index) + ".avatars.json");
        storage::atomic_write(path, "old");
        std::filesystem::last_write_time(path, timestamp);
    }
    storage::atomic_write(root_ / "credentials.json", "unrelated");
    avatars_detail::Directory directory(root_);
    directory.prepare(current);
    EXPECT_EQ(storage::read(current), "old");
    EXPECT_FALSE(std::filesystem::exists(root_ / "1.avatars.json"));
    EXPECT_TRUE(std::filesystem::exists(root_ / "2.avatars.json"));
    EXPECT_EQ(storage::read(root_ / "credentials.json"), "unrelated");
    std::size_t count{};
    for (const auto& entry : std::filesystem::directory_iterator(root_))
        count += avatars_detail::classify(entry.path().filename().string()) == avatars_detail::Entry::Identity;
    EXPECT_EQ(count, avatars_detail::kIdentityFiles);
}

TEST_F(AvatarCapacity, DiskByteLimitIncludesOldCurrentAndMaximumAtomicReplacement) {
    const auto current = root_ / "0.avatars.json";
    for (int index = 0; index < 6; ++index) {
        const auto path = root_ / (std::to_string(index) + ".avatars.json");
        storage::atomic_write(path, "x");
        std::filesystem::resize_file(path, kMaximumAvatarResponseBytes);
        std::filesystem::last_write_time(path, std::filesystem::file_time_type::clock::now() - (10 - index) * 1h);
    }
    avatars_detail::Directory directory(root_);
    directory.prepare(current, kMaximumAvatarResponseBytes);
    EXPECT_TRUE(std::filesystem::exists(current));
    EXPECT_FALSE(std::filesystem::exists(root_ / "1.avatars.json"));
    EXPECT_FALSE(std::filesystem::exists(root_ / "2.avatars.json"));
    std::uintmax_t bytes{};
    for (const auto& entry : std::filesystem::directory_iterator(root_))
        bytes += entry.file_size();
    EXPECT_LE(bytes + kMaximumAvatarResponseBytes, avatars_detail::kDirectoryBytes);
    EXPECT_TRUE(std::filesystem::exists(root_ / "3.avatars.json"));
    // Check the peak with a real temporary file before atomic replacement commits.
    {
        AtomicFile output(current);
        output.write(std::string(kMaximumAvatarResponseBytes, 'x'));
        bytes = 0;
        for (const auto& entry : std::filesystem::directory_iterator(root_))
            bytes += entry.file_size();
        EXPECT_LE(bytes, avatars_detail::kDirectoryBytes);
    }
    EXPECT_EQ(std::filesystem::file_size(current), kMaximumAvatarResponseBytes);
}

TEST_F(AvatarCapacity, DiskCleansCrashTemporariesAndRejectsUnreclaimableCurrent) {
    const auto current = root_ / "0.avatars.json";
    storage::atomic_write(current, "preserve");
    storage::atomic_write(root_ / "0.avatars.json.tmp.Ab1234", "stale current");
    storage::atomic_write(root_ / "1.avatars.json.tmp.aB5678", "stale other");
    storage::atomic_write(root_ / "notes.avatars.json.tmp.Ab1234", "unrelated");
    avatars_detail::Directory directory(root_);
    directory.prepare(current);
    EXPECT_FALSE(std::filesystem::exists(root_ / "0.avatars.json.tmp.Ab1234"));
    EXPECT_FALSE(std::filesystem::exists(root_ / "1.avatars.json.tmp.aB5678"));
    EXPECT_EQ(storage::read(root_ / "notes.avatars.json.tmp.Ab1234"), "unrelated");
    std::filesystem::resize_file(current, avatars_detail::kDirectoryBytes + 1);
    try {
        directory.prepare(current);
        FAIL() << "expected directory capacity error";
    } catch (const http::CapacityError& error) {
        EXPECT_NE(std::string(error.what()).find("current identity is preserved"), std::string::npos);
    }
    EXPECT_EQ(std::filesystem::file_size(current), avatars_detail::kDirectoryBytes + 1);
}

TEST_F(AvatarCapacity, DiskLockPreventsDeletingAnActiveAtomicFileAndRejectsSymlinks) {
    const auto current = root_ / "0.avatars.json";
    {
        avatars_detail::Directory directory(root_);
        AtomicFile output(current);
        output.write("active");
        EXPECT_THROW(avatars_detail::Directory competing(root_), std::runtime_error);
        output.commit();
    }
    const auto unrelated = root_ / "private.json";
    storage::atomic_write(unrelated, "private");
    std::filesystem::create_symlink(unrelated, root_ / "1.avatars.json");
    avatars_detail::Directory directory(root_);
    EXPECT_THROW(directory.prepare(current), http::CapacityError);
    EXPECT_EQ(storage::read(current), "active");
    EXPECT_EQ(storage::read(unrelated), "private");
}

TEST_F(AvatarCapacity, DiskDirectoryLockExcludesAnotherProcess) {
    // Fork before starting a service/server thread; the child closes its inherited lock.
    const auto parent_lock = ::open(root_.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    ASSERT_GE(parent_lock, 0);
    ASSERT_EQ(::flock(parent_lock, LOCK_EX | LOCK_NB), 0);
    const auto child = ::fork();
    if (child == 0) {
        ::close(parent_lock);
        try {
            avatars_detail::Directory competing(root_);
            ::_exit(1);
        } catch (const std::runtime_error&) {
            ::_exit(0);
        }
    }
    if (child < 0) {
        ::close(parent_lock);
        FAIL() << "fork failed";
    }
    int status{};
    pid_t waited;
    do {
        waited = ::waitpid(child, &status, 0);
    } while (waited < 0 && errno == EINTR);
    ::close(parent_lock);
    ASSERT_EQ(waited, child);
    ASSERT_TRUE(WIFEXITED(status));
    EXPECT_EQ(WEXITSTATUS(status), 0);
    EXPECT_NO_THROW(avatars_detail::Directory unlocked(root_));
}

TEST_F(AvatarCapacity, CachedSnapshotsKeepAccountIsolation) {
    Server server({{{}, "304 Not Modified"}, {{}, "304 Not Modified"}, {{}, "304 Not Modified"}});
    auto session = std::make_shared<auth_session::State>();
    auto auth = std::make_shared<auth_session::TestAuth>(server.url(), session);
    for (const std::string user : {"account-a", "account-b"}) {
        auto body = document();
        const auto identity = server.url() + "\n" + user;
        body["identity"] = identity;
        body["user"] = {{"url", user}};
        storage::atomic_write(cache(identity), body.dump());
    }
    EventBus events;
    Avatars service(auth, session, events, {{"data_dir", root_.string()}, {"timeout_ms", 2000}});
    for (const std::string user : {"account-a", "account-b", "account-a"}) {
        auth->select(user);
        const auto result = service.sync_avatars(false).get();
        EXPECT_TRUE(result.not_modified);
        EXPECT_EQ(result.user.at("url").get<std::string>(), user);
    }
    service.stop();
}

TEST_F(AvatarCapacity, ManyAccountsRemainBoundedAndRecentAccountRestoresItsOwnCache) {
    const auto rotations = 2 * avatars_detail::kIdentityFiles + 1;
    std::vector<Reply> replies(rotations, {document().dump()});
    replies.push_back({{}, "304 Not Modified"});
    Server server(std::move(replies));
    auto session = std::make_shared<auth_session::State>();
    auto auth = std::make_shared<auth_session::TestAuth>(server.url(), session);
    EventBus events;
    Avatars service(auth, session, events, {{"data_dir", root_.string()}, {"timeout_ms", 2000}});
    for (std::size_t index = 0; index < rotations; ++index) {
        const auto user = "account-" + std::to_string(index);
        auth->select(user);
        EXPECT_EQ(service.sync_avatars(true).get().revision, "1");
        const auto current = cache(server.url() + "\n" + user);
        EXPECT_EQ(Json::parse(storage::read(current)).at("identity").get<std::string>(), server.url() + "\n" + user);
        std::filesystem::last_write_time(current, std::filesystem::file_time_type::clock::now() -
                                                      std::chrono::hours(rotations - index));
        std::size_t count{};
        std::uintmax_t bytes{};
        for (const auto& entry : std::filesystem::directory_iterator(root_)) {
            ++count;
            bytes += entry.file_size();
        }
        EXPECT_LE(count, avatars_detail::kIdentityFiles);
        EXPECT_LE(bytes, avatars_detail::kDirectoryBytes);
    }
    service.stop();
    auth->select("account-" + std::to_string(rotations - 2));
    Avatars restored(auth, session, events, {{"data_dir", root_.string()}, {"timeout_ms", 2000}});
    EXPECT_TRUE(restored.sync_avatars(false).get().not_modified);
    EXPECT_EQ(server.requests.load(), rotations + 1);
    restored.stop();
}
} // namespace
