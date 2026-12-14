/**
 * 依赖 Linux 回环套接字、libcurl 与 GTest，验证接收预算、取消及原子下载边界。
 * 独立目标链接 agentluo_kernel、CURL::libcurl、GTest::gtest_main，不依赖 Python 或外网。
 */
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/base.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <string>
#include <utility>
#include <agentluo/support/sync/sync_wire.hpp>
#include <agentluo/support/async_service.hpp>
#include <agentluo/support/http_stream.hpp>
#include <algorithm>
#include <arpa/inet.h>
#include <array>
#include <atomic>
#include <cerrno>
#include <charconv>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <future>
#include <gtest/gtest.h>
#include <iterator>
#include <optional>
#include <poll.h>
#include <stdexcept>
#include <sys/socket.h>
#include <sys/time.h>
#include <system_error>
#include <thread>
#include <unistd.h>
#include <vector>

namespace {
using namespace agentluo;
using namespace std::chrono_literals;
constexpr std::size_t kMib = 1024 * 1024;
enum class Framing {
    length,
    chunked,
    close
};
struct Reply {
    std::string body;
    std::size_t generated_bytes{};
    Framing framing{Framing::length};
    std::string status{"200 OK"};
    std::string extra_headers;
    std::string preamble;
};

// 每条回复使用一个连接；固定小块发送，避免测试服务器自己缓冲大媒体。
class HttpServer {
    int listener_{-1};
    std::thread worker_;
    std::vector<Reply> replies_;
    std::atomic<bool> stopping_{};
    unsigned short port_{};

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
    static bool receive_request(int socket) {
        std::string request;
        std::array<char, 4096> bytes;
        for (;;) {
            const auto count = ::recv(socket, bytes.data(), bytes.size(), 0);
            if (count < 0 && errno == EINTR)
                continue;
            if (count <= 0 || request.size() + static_cast<std::size_t>(count) > 65536)
                return false;
            request.append(bytes.data(), static_cast<std::size_t>(count));
            const auto header_end = request.find("\r\n\r\n");
            if (header_end == request.npos)
                continue;
            const auto length_header = request.find("Content-Length: ");
            std::size_t body_size{};
            if (length_header != request.npos) {
                const auto begin = request.data() + length_header + 16;
                if (std::from_chars(begin, request.data() + header_end, body_size).ec != std::errc{})
                    return false;
            }
            if (request.size() - header_end - 4 >= body_size)
                return true;
        }
    }
    static void send_reply(int socket, const Reply& reply) {
        const auto size = reply.body.empty() ? reply.generated_bytes : reply.body.size();
        std::string header = reply.preamble + "HTTP/1.1 " + reply.status + "\r\nConnection: close\r\n";
        if (reply.framing == Framing::length)
            header += "Content-Length: " + std::to_string(size) + "\r\n";
        if (reply.framing == Framing::chunked)
            header += "Transfer-Encoding: chunked\r\n";
        if (!send_all(socket, header + reply.extra_headers + "\r\n"))
            return;
        std::array<char, 4096> generated;
        generated.fill('x');
        for (std::size_t offset = 0; offset < size;) {
            const auto count = std::min(generated.size(), size - offset);
            const std::string_view bytes(reply.body.empty() ? generated.data() : reply.body.data() + offset, count);
            if (reply.framing == Framing::chunked) {
                char chunk_size[32];
                const auto characters = std::snprintf(chunk_size, sizeof(chunk_size), "%zx\r\n", count);
                if (characters <= 0 || static_cast<std::size_t>(characters) >= sizeof(chunk_size))
                    return;
                if (!send_all(socket, {chunk_size, static_cast<std::size_t>(characters)}))
                    return;
            }
            if (!send_all(socket, bytes))
                return;
            if (reply.framing == Framing::chunked && !send_all(socket, "\r\n"))
                return;
            offset += count;
        }
        if (reply.framing == Framing::chunked)
            send_all(socket, "0\r\n\r\n");
    }
    void serve() {
        for (const auto& reply : replies_) {
            pollfd ready{listener_, POLLIN, 0};
            int poll_result;
            do {
                poll_result = ::poll(&ready, 1, 5000);
            } while (poll_result < 0 && errno == EINTR && !stopping_);
            if (poll_result <= 0 || stopping_)
                return;
            int socket;
            do {
                socket = ::accept(listener_, nullptr, nullptr);
            } while (socket < 0 && errno == EINTR && !stopping_);
            if (socket < 0)
                return;
            const timeval timeout{2, 0};
            ::setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
            ::setsockopt(socket, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
            if (receive_request(socket))
                send_reply(socket, reply);
            ::shutdown(socket, SHUT_RDWR);
            ::close(socket);
        }
    }

  public:
    explicit HttpServer(std::vector<Reply> replies) : replies_(std::move(replies)) {
        listener_ = ::socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
        if (listener_ < 0)
            throw std::runtime_error("test socket failed");
        sockaddr_in address{};
        address.sin_family = AF_INET;
        address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (::bind(listener_, reinterpret_cast<const sockaddr*>(&address), sizeof(address)) != 0 ||
            ::listen(listener_, 4) != 0) {
            ::close(listener_);
            throw std::runtime_error("test listen failed");
        }
        socklen_t length = sizeof(address);
        if (::getsockname(listener_, reinterpret_cast<sockaddr*>(&address), &length) != 0) {
            ::close(listener_);
            throw std::runtime_error("test socket address failed");
        }
        port_ = ntohs(address.sin_port);
        worker_ = std::thread([this] {
            serve();
        });
    }
    ~HttpServer() {
        stopping_ = true;
        ::shutdown(listener_, SHUT_RDWR);
        if (worker_.joinable())
            worker_.join();
        ::close(listener_);
    }
    std::string url() const {
        return "http://127.0.0.1:" + std::to_string(port_);
    }
};

class HttpCapacity : public ::testing::Test {
  protected:
    std::filesystem::path directory_;
    std::optional<std::string> previous_no_proxy_;
    void SetUp() override {
        if (const auto value = std::getenv("no_proxy"))
            previous_no_proxy_ = value;
        ASSERT_EQ(::setenv("no_proxy", "127.0.0.1,localhost", 1), 0);
        auto pattern = (std::filesystem::temp_directory_path() / "agentluo-http-XXXXXX").string();
        const auto made = ::mkdtemp(pattern.data());
        ASSERT_NE(made, nullptr);
        directory_ = made;
    }
    void TearDown() override {
        std::filesystem::remove_all(directory_);
        if (previous_no_proxy_)
            ::setenv("no_proxy", previous_no_proxy_->c_str(), 1);
        else
            ::unsetenv("no_proxy");
    }
    static std::string read(const std::filesystem::path& path) {
        std::ifstream file(path);
        return {std::istreambuf_iterator<char>(file), {}};
    }
};

class TestAuth final : public IAuthService {
    std::string server_;
    AuthTokens tokens_{"login", "message", "user"};

  public:
    unsigned refresh_count{};
    explicit TestAuth(std::string server) : server_(std::move(server)) {
    }
    std::string server_url() const override {
        return server_;
    }
    std::optional<AuthTokens> tokens() const override {
        return tokens_;
    }
    std::shared_future<AuthTokens> refresh_message_token(std::string rejected) override {
        if (rejected != tokens_.message_token)
            throw std::runtime_error("unexpected rejected token");
        ++refresh_count;
        tokens_.message_token = "refreshed";
        std::promise<AuthTokens> result;
        result.set_value(tokens_);
        return result.get_future().share();
    }
    std::future<AuthTokens> login(std::string, std::string, std::string) override {
        throw std::logic_error("unused");
    }
    std::future<AuthTokens> auto_login(std::string, std::string) override {
        throw std::logic_error("unused");
    }
    std::future<Json> register_account(Json) override {
        throw std::logic_error("unused");
    }
    std::future<Json> reset_account(Json) override {
        throw std::logic_error("unused");
    }
    std::future<Json> get_agreement_policy() override {
        throw std::logic_error("unused");
    }
    std::future<AgreementDocument> agreement() override {
        throw std::logic_error("unused");
    }
    std::future<void> accept_agreement(Json) override {
        throw std::logic_error("unused");
    }
    void logout() override {
    }
};

TEST_F(HttpCapacity, BufferedDefaultRejectsAllThreeBodyFramings) {
    for (const auto framing : {Framing::length, Framing::chunked, Framing::close}) {
        HttpServer server({Reply{.generated_bytes = kMib + 1, .framing = framing}});
        EXPECT_THROW(http::request("GET", server.url()), http::CapacityError);
    }
}

TEST_F(HttpCapacity, ExactBoundaryAndExplicitBufferedAllowance) {
    HttpServer exact({Reply{.generated_bytes = kMib}});
    EXPECT_EQ(http::request("GET", exact.url()).bytes.size(), kMib);
    HttpServer larger({Reply{.generated_bytes = kMib + 1}});
    const auto response = http::request(
        "GET", larger.url(), nullptr, {}, 3000, {}, {}, {.body_bytes = 2 * kMib, .buffered_bytes = 2 * kMib});
    EXPECT_EQ(response.bytes.size(), kMib + 1);
}

TEST_F(HttpCapacity, LargeDiskAllowanceDoesNotIncreaseBufferedOrErrorAllowance) {
    HttpServer buffered({Reply{.generated_bytes = kMib + 1}});
    EXPECT_THROW(
        http::stream_request("GET", buffered.url(), {}, {}, {}, 3000, {}, nullptr, {}, {.body_bytes = 512 * kMib}),
        http::CapacityError);
    HttpServer error({Reply{.generated_bytes = 64 * 1024 + 1, .status = "503 Unavailable"}});
    std::size_t written{};
    EXPECT_THROW(http::stream_request("GET",
                                      error.url(),
                                      {},
                                      {},
                                      {},
                                      3000,
                                      [&](auto bytes) {
                                          written += bytes.size();
                                      },
                                      nullptr,
                                      {},
                                      {.body_bytes = 512 * kMib}),
                 http::CapacityError);
    EXPECT_EQ(written, 0u);
}

TEST_F(HttpCapacity, StreamLimitIsCheckedBeforeSinkAndAtomicDestinationSurvives) {
    const auto destination = directory_ / "media.bin";
    {
        std::ofstream file(destination);
        file << "previous";
    }
    HttpServer server({Reply{.generated_bytes = 128 * 1024, .framing = Framing::chunked}});
    std::size_t written{};
    EXPECT_THROW(
        {
            AtomicFile file(destination);
            http::stream_request("GET",
                                 server.url(),
                                 {},
                                 {},
                                 {},
                                 3000,
                                 [&](auto bytes) {
                                     written += bytes.size();
                                     file.write(bytes);
                                 },
                                 nullptr,
                                 {},
                                 {.body_bytes = 32768});
            file.commit();
        },
        http::CapacityError);
    EXPECT_LE(written, 32768u);
    EXPECT_EQ(read(destination), "previous");
    EXPECT_EQ(std::distance(std::filesystem::directory_iterator(directory_), std::filesystem::directory_iterator{}), 1);
}

TEST_F(HttpCapacity, ApprovedLargeStreamWritesNoResponseBuffer) {
    HttpServer server({Reply{.generated_bytes = 2 * kMib + 17, .framing = Framing::chunked}});
    const auto destination = directory_ / "large.bin";
    AtomicFile file(destination);
    const auto response = http::stream_request("GET",
                                               server.url(),
                                               {},
                                               {},
                                               {},
                                               3000,
                                               [&](auto bytes) {
                                                   file.write(bytes);
                                               },
                                               nullptr,
                                               {},
                                               {.body_bytes = 3 * kMib});
    file.commit();
    EXPECT_EQ(response.status, 200);
    EXPECT_TRUE(response.bytes.empty());
    EXPECT_EQ(std::filesystem::file_size(destination), 2 * kMib + 17);
}

TEST_F(HttpCapacity, CancellationBeforeRequestAndInsideSinkIsExplicit) {
    std::atomic<bool> cancelled{true};
    EXPECT_THROW(http::request("GET", "http://127.0.0.1:1", nullptr, {}, 3000, {}, {}, {}, &cancelled),
                 http::TransportError);
    EXPECT_THROW(http::stream_request("GET", "http://127.0.0.1:1", {}, {}, {}, 3000, {}, &cancelled),
                 http::TransportError);
    cancelled = false;
    HttpServer server({Reply{.generated_bytes = 2 * kMib}});
    const auto destination = directory_ / "cancelled.bin";
    EXPECT_THROW(
        {
            AtomicFile file(destination);
            http::stream_request("GET",
                                 server.url(),
                                 {},
                                 {},
                                 {},
                                 3000,
                                 [&](auto bytes) {
                                     file.write(bytes);
                                     cancelled = true;
                                 },
                                 &cancelled,
                                 {},
                                 {.body_bytes = 3 * kMib});
            file.commit();
        },
        http::TransportError);
    EXPECT_FALSE(std::filesystem::exists(destination));
    EXPECT_TRUE(std::filesystem::is_empty(directory_));
}

TEST_F(HttpCapacity, SinkExceptionAndCapacityExceptionReachFutureUnchanged) {
    struct SinkFailure : std::runtime_error {
        using std::runtime_error::runtime_error;
    };
    ServiceExecutor executor;
    HttpServer sink_server({Reply{.body = "body"}});
    auto sink_future = executor.submit([&] {
        http::stream_request("GET", sink_server.url(), {}, {}, {}, 3000, [](auto) {
            throw SinkFailure("disk full");
        });
    });
    ASSERT_EQ(sink_future.wait_for(5s), std::future_status::ready);
    EXPECT_THROW(sink_future.get(), SinkFailure);
    HttpServer capacity_server({Reply{.generated_bytes = kMib + 1}});
    auto capacity_future = executor.submit([&] {
        http::request("GET", capacity_server.url());
    });
    ASSERT_EQ(capacity_future.wait_for(5s), std::future_status::ready);
    EXPECT_THROW(capacity_future.get(), http::CapacityError);
}

TEST_F(HttpCapacity, HttpErrorsKeepProtocolStatusAndJson) {
    for (bool streaming : {false, true}) {
        HttpServer server({Reply{.body = R"({"code":"BUSY","detail":"retry"})", .status = "409 Conflict"}});
        const auto response = streaming ? http::stream_request("GET", server.url(), {}, {}, {}, 3000)
                                        : http::request("GET", server.url());
        try {
            response.checked();
            FAIL() << "expected ProtocolError";
        } catch (const ProtocolError& error) {
            EXPECT_EQ(error.status, 409);
            EXPECT_EQ(error.code, "BUSY");
        }
    }
}

TEST_F(HttpCapacity, HeadersHaveByteAndFieldBudgets) {
    HttpServer bytes({Reply{.extra_headers = "X-Large: " + std::string(65536, 'h') + "\r\n"}});
    EXPECT_THROW(http::request("GET", bytes.url()), http::CapacityError);
    std::string fields;
    for (unsigned number = 0; number < 129; ++number)
        fields += "X-" + std::to_string(number) + ": v\r\n";
    HttpServer count({Reply{.extra_headers = fields}});
    EXPECT_THROW(http::stream_request("GET", count.url(), {}, {}, {}, 3000), http::CapacityError);
}

TEST_F(HttpCapacity, InformationalHeadersDoNotContaminateFinalResponse) {
    HttpServer server({Reply{.body = "ok",
                             .extra_headers = "Content-Type: image/png\r\n",
                             .preamble = "HTTP/1.1 100 Continue\r\nX-Interim: ignored\r\n\r\n"}});
    bool headers_called{};
    std::string body;
    const auto response = http::stream_request(
        "GET",
        server.url(),
        {},
        {},
        {},
        3000,
        [&](auto bytes) {
            EXPECT_TRUE(headers_called);
            body.append(bytes);
        },
        nullptr,
        {},
        {},
        [&](const http::Response& headers) {
            headers_called = true;
            EXPECT_EQ(headers.status, 200);
            EXPECT_EQ(headers.headers.at("content-type"), "image/png");
            EXPECT_EQ(headers.content_type, "image/png");
        });
    EXPECT_EQ(response.status, 200);
    EXPECT_EQ(body, "ok");
    EXPECT_FALSE(response.headers.contains("x-interim"));
}

TEST_F(HttpCapacity, CallbackOverflowNeverCrossesCBoundary) {
    http::receive_detail::Context context;
    char data{};
    EXPECT_EQ(http::receive_detail::receive_body(&data, SIZE_MAX, 2, &context), 0u);
    ASSERT_TRUE(context.error);
    EXPECT_THROW(std::rethrow_exception(context.error), http::CapacityError);
}

TEST_F(HttpCapacity, MediaDownloadStreamsToTypedAtomicFileAfterOneTokenRefresh) {
    HttpServer server({Reply{.body = R"({"history_epoch":"epoch","items":[{"message_uuid":"uuid","purpose":"image","available":true}]})"},
                       Reply{.generated_bytes = 65537, .status = "401 Unauthorized"},
                       Reply{.generated_bytes = 2 * kMib, .extra_headers = "Content-Type: image/png\r\n"}});
    TestAuth auth(server.url());
    auto session = std::make_shared<auth_session::State>();
    const auto medium = sync_wire::download_media(
        auth,
        "character",
        "epoch",
        "uuid",
        "image",
        3000,
        {},
        [&](const std::string& extension) {
            return (directory_ / ("media." + extension)).string();
        },
        3 * kMib, nullptr, session, auth_session::capture(auth, session));
    ASSERT_TRUE(medium);
    ASSERT_TRUE(medium->staged_file_);
    medium->staged_file_->commit();
    EXPECT_EQ(auth.refresh_count, 1u);
    EXPECT_EQ(medium->extension_, "png");
    EXPECT_EQ(medium->size_bytes_, 2 * kMib);
    EXPECT_EQ(std::filesystem::file_size(medium->path_), 2 * kMib);
    EXPECT_EQ(std::distance(std::filesystem::directory_iterator(directory_), std::filesystem::directory_iterator{}), 1);
}

TEST_F(HttpCapacity, MediaCapacityFailureLeavesPreviousFileAndNoTemporaryFile) {
    const auto destination = directory_ / "media.png";
    {
        std::ofstream file(destination);
        file << "previous";
    }
    HttpServer server({Reply{.body = R"({"history_epoch":"epoch","items":[{"message_uuid":"uuid","purpose":"image","available":true}]})"},
                       Reply{.generated_bytes = 16384, .extra_headers = "Content-Type: image/png\r\n"}});
    TestAuth auth(server.url());
    auto session = std::make_shared<auth_session::State>();
    EXPECT_THROW(sync_wire::download_media(
                     auth,
                     "character",
                     "epoch",
                     "uuid",
                     "image",
                     3000,
                     {},
                     [&](const std::string&) {
                         return destination.string();
                     },
                     8192, nullptr, session, auth_session::capture(auth, session)),
                 http::CapacityError);
    EXPECT_EQ(read(destination), "previous");
    EXPECT_EQ(std::distance(std::filesystem::directory_iterator(directory_), std::filesystem::directory_iterator{}), 1);
}

TEST_F(HttpCapacity, HeaderSinkExceptionStopsBeforeBodySink) {
    struct HeaderFailure : std::logic_error {
        using std::logic_error::logic_error;
    };
    HttpServer server({Reply{.body = "body"}});
    std::size_t written{};
    EXPECT_THROW(http::stream_request(
                     "GET",
                     server.url(),
                     {},
                     {},
                     {},
                     3000,
                     [&](auto bytes) {
                         written += bytes.size();
                     },
                     nullptr,
                     {},
                     {},
                     [](const http::Response&) {
                         throw HeaderFailure("cannot create output");
                     }),
                 HeaderFailure);
    EXPECT_EQ(written, 0u);
}

TEST_F(HttpCapacity, Oversized401BodyStillRefreshesOnlyOnce) {
    HttpServer server({Reply{.generated_bytes = 65537, .status = "401 Unauthorized"}, Reply{.body = "ok"}});
    TestAuth auth(server.url());
    const auto response = http::authorized(auth, "GET", "/");
    EXPECT_EQ(response.status, 200);
    EXPECT_EQ(auth.refresh_count, 1u);
    HttpServer rejected({Reply{.generated_bytes = 65537, .status = "401 Unauthorized"},
                         Reply{.generated_bytes = 65537, .status = "401 Unauthorized"}});
    TestAuth still_rejected(rejected.url());
    EXPECT_THROW(http::authorized(still_rejected, "GET", "/"), http::CapacityError);
    EXPECT_EQ(still_rejected.refresh_count, 1u);
}

TEST_F(HttpCapacity, ZeroBudgetAcceptsEmptyResponseAndHttpWhitelistRemains) {
    HttpServer server({Reply{}});
    EXPECT_EQ(
        http::request("GET", server.url(), nullptr, {}, 3000, {}, {}, {.body_bytes = 0, .buffered_bytes = 0}).status,
        200);
    EXPECT_THROW(http::request("GET", "file:///not-an-http-resource"), http::TransportError);
}
} // 匿名命名空间
