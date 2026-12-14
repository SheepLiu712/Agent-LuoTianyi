/**
 * 依赖内核模块管理器与配对测试服务，验证二维码、局域网 HTTP、安全校验和会话状态。
 */
#include <agentluo/support/module_config.hpp>
#include <agentluo/contracts/ui_action.hpp>
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/pairing.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#include <agentluo/kernel/module_manager.hpp>
#include "kernel_control_fixture.hpp"
#include <algorithm>
#include <array>
#include <cctype>
#include <cerrno>
#include <chrono>
#include <cstdlib>
#include <dlfcn.h>
#include <filesystem>
#include <future>
#include <gtest/gtest.h>
#include <map>
#include <netinet/in.h>
#include <poll.h>
#include <sstream>
#include <sys/socket.h>
#include <thread>
#include <unistd.h>

namespace {
using namespace agentluo;
using namespace std::chrono_literals;
struct Socket {
    int fd{-1};
    explicit Socket(int value) : fd(value) {
        if (fd < 0)
            throw std::runtime_error("test socket failed");
    }
    ~Socket() {
        if (fd >= 0)
            ::close(fd);
    }
    Socket(const Socket&) = delete;
    Socket& operator=(const Socket&) = delete;
};
struct Reply {
    int status{};
    std::string raw, body;
    Json json() const {
        return Json::parse(body);
    }
};
std::string decode_base64(const std::string& text) {
    const std::string alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    unsigned bits = 0;
    int count = 0;
    std::string bytes;
    for (char c : text) {
        if (c == '=')
            break;
        const auto n = alphabet.find(c);
        if (n == std::string::npos)
            throw std::runtime_error("invalid base64 in pairing QR");
        bits = (bits << 6) | static_cast<unsigned>(n);
        count += 6;
        if (count >= 8) {
            count -= 8;
            bytes += static_cast<char>((bits >> count) & 255);
        }
    }
    return bytes;
}
// 从导出的 SVG 解码版本 3 的字节载荷，并验证全部 RS 伴随式。
// 本测试不包含或链接任何生产实现。
std::string decode_qr(const std::string& uri, const std::vector<std::string>& rows) {
    const auto svg = decode_base64(uri.substr(uri.find(',') + 1));
    std::array<std::array<bool, 29>, 29> matrix{};
    const auto path = svg.find("<path d=\"");
    if (path == std::string::npos)
        throw std::runtime_error("missing QR dark path");
    for (auto pos = svg.find('M', path); pos != std::string::npos; pos = svg.find('M', pos + 1)) {
        int x = 0, y = 0;
        std::istringstream in(svg.substr(pos + 1));
        in >> x >> y;
        if (x < 4 || x > 32 || y < 4 || y > 32)
            throw std::runtime_error("QR quiet zone overwritten");
        matrix[y - 4][x - 4] = true;
    }
    for (std::size_t y = 0; y < matrix.size(); ++y)
        for (std::size_t x = 0; x < matrix[y].size(); ++x)
            EXPECT_EQ(matrix[y][x], rows.at(y).at(x) == '1') << "QR module " << x << ',' << y;
    // 在两份格式信息中检查独立 BCH 编码的 L/mask-0 格式。
    unsigned remainder = 8U << 10;
    for (int i = 14; i >= 10; --i)
        if ((remainder >> i) & 1)
            remainder ^= 0x537U << (i - 10);
    const unsigned format = ((8U << 10) | remainder) ^ 0x5412U;
    std::vector<std::pair<int, int>> format_a, format_b;
    for (int i = 0; i < 6; ++i)
        format_a.emplace_back(8, i);
    format_a.insert(format_a.end(), {{8, 7}, {8, 8}, {7, 8}});
    for (int i = 5; i >= 0; --i)
        format_a.emplace_back(i, 8);
    for (int i = 28; i >= 21; --i)
        format_b.emplace_back(i, 8);
    for (int i = 22; i <= 28; ++i)
        format_b.emplace_back(8, i);
    for (int i = 0; i < 15; ++i) {
        const auto [ax, ay] = format_a[i];
        const auto [bx, by] = format_b[i];
        if (matrix[ay][ax] != (((format >> i) & 1) != 0) || matrix[by][bx] != matrix[ay][ax])
            throw std::runtime_error("QR format bits invalid");
    }
    if (!matrix[21][8])
        throw std::runtime_error("QR fixed dark module missing");
    auto function = [](int x, int y) {
        return x == 6 || y == 6 || (x <= 8 && y <= 8) || (x >= 21 && y <= 8) || (x <= 8 && y >= 21) ||
               (x >= 20 && x <= 24 && y >= 20 && y <= 24);
    };
    std::vector<bool> bits;
    for (int x = 28, direction = -1; x > 0; x -= 2, direction = -direction) {
        if (x == 6)
            x = 5;
        for (int step = 0; step < 29; ++step) {
            const int y = direction < 0 ? 28 - step : step;
            for (int dx = 0; dx < 2; ++dx)
                if (!function(x - dx, y))
                    bits.push_back(matrix[y][x - dx] ^ ((x - dx + y) % 2 == 0));
        }
    }
    if (bits.size() != 567)
        throw std::runtime_error("QR data placement size mismatch");
    auto read = [&](std::size_t pos, int length) {
        unsigned result = 0;
        for (int i = 0; i < length; ++i)
            result = (result << 1) | bits.at(pos + static_cast<std::size_t>(i));
        return result;
    };
    if (read(0, 4) != 4)
        throw std::runtime_error("QR is not byte mode");
    const auto length = read(4, 8);
    if (length > 53)
        throw std::runtime_error("QR length exceeds v3-L capacity");
    auto gf = [](unsigned a, unsigned b) {
        unsigned result = 0;
        while (b) {
            if (b & 1)
                result ^= a;
            b >>= 1;
            a <<= 1;
            if (a & 256)
                a ^= 285;
        }
        return result;
    };
    for (unsigned root = 1, i = 0; i < 15; ++i, root = gf(root, 2)) {
        unsigned syndrome = 0;
        for (int word = 0; word < 70; ++word)
            syndrome = gf(syndrome, root) ^ read(word * 8, 8);
        if (syndrome)
            throw std::runtime_error("QR Reed-Solomon syndrome failed");
    }
    std::string text;
    for (unsigned i = 0; i < length; ++i)
        text += static_cast<char>(read(12 + i * 8, 8));
    return text;
}
class Pairing : public ::testing::Test {
  protected:
    EventBus events;
    ServiceRegistry services;
    ModuleManager manager{events, services, AGENTLUO_TEST_MODULE_DIR, agentluo::validate_contracts_abi};
    test::KernelControlFixture control_host{manager, services};
    std::shared_ptr<IPairingService> pairing;
    std::filesystem::path temporary;
    int port{};
    void SetUp() override {
        auto pattern = (std::filesystem::temp_directory_path() / "agentluo-pairing-XXXXXX").string();
        const auto* made = ::mkdtemp(pattern.data());
        ASSERT_NE(made, nullptr);
        temporary = made;
        RuntimePaths paths;
        paths.config_dir = (temporary / "config").string();
        paths.data_dir = (temporary / "data").string();
        manager.set_runtime_paths(paths);
    }
    void TearDown() override {
        manager.unload_all();
        pairing.reset();
        manager.tick_all(0);
        manager.tick_all(0);
        // mkdtemp 返回的正是此目录；不删除其外的任何内容。
        if (!temporary.empty())
            std::filesystem::remove_all(temporary);
    }
    void load(Json config = Json::object()) {
        config["bind_address"] = "127.0.0.1";
        config["port"] = 0;
        ASSERT_TRUE(manager.load_module({"pairing", {}, agentluo::encode_module_config(config)})) << manager.last_error();
        pairing = services.find<IPairingService>();
        ASSERT_TRUE(pairing);
        const auto url = pairing->url();
        ASSERT_TRUE(url.starts_with("http://127.0.0.1:"));
        port = std::stoi(url.substr(url.rfind(':') + 1));
        ASSERT_GT(port, 0);
    }
    Reply raw(const std::string& request, std::size_t fragment = 0) const {
        Socket socket(::socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0));
        sockaddr_in address{};
        address.sin_family = AF_INET;
        address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        address.sin_port = htons(static_cast<std::uint16_t>(port));
        if (::connect(socket.fd, reinterpret_cast<sockaddr*>(&address), sizeof(address)) != 0)
            throw std::runtime_error("test connect failed");
        for (std::size_t offset = 0; offset < request.size();) {
            const auto n = ::send(socket.fd,
                                  request.data() + offset,
                                  fragment ? std::min(fragment, request.size() - offset) : request.size() - offset,
                                  MSG_NOSIGNAL);
            if (n < 0 && errno == EINTR)
                continue;
            if (n <= 0)
                break; // 超限输入可能在全部发送完成前被拒绝。
            offset += static_cast<std::size_t>(n);
        }
        Reply reply;
        const auto deadline = std::chrono::steady_clock::now() + 3s;
        while (std::chrono::steady_clock::now() < deadline) {
            pollfd poll{socket.fd, POLLIN, 0};
            if (::poll(&poll, 1, 100) < 0) {
                if (errno == EINTR)
                    continue;
                throw std::runtime_error("test poll failed");
            }
            if (!poll.revents)
                continue;
            char data[4096];
            const auto n = ::recv(socket.fd, data, sizeof(data), 0);
            if (n <= 0) {
                if (n < 0 && errno != ECONNRESET)
                    throw std::runtime_error("test recv failed");
                if (reply.raw.empty())
                    return reply;
                const auto end = reply.raw.find("\r\n\r\n");
                if (end == std::string::npos)
                    throw std::runtime_error("test response headers incomplete");
                reply.status = std::stoi(reply.raw.substr(9, 3));
                reply.body = reply.raw.substr(end + 4);
                return reply;
            }
            reply.raw.append(data, static_cast<std::size_t>(n));
        }
        throw std::runtime_error("test HTTP response timed out");
    }
    std::string host() const {
        return "127.0.0.1:" + std::to_string(port);
    }
    Reply request(const std::string& method,
                  const std::string& path,
                  const std::string& body = {},
                  const std::string& token = {},
                  const std::string& extra = {}) const {
        return raw(method + " " + path + " HTTP/1.1\r\nHost: " + host() + "\r\nContent-Type: application/json\r\n" +
                   (token.empty() ? "" : "Authorization: Bearer " + token + "\r\n") + extra +
                   "Content-Length: " + std::to_string(body.size()) + "\r\n\r\n" + body);
    }
    Reply pair_code(const std::string& code) const {
        return request("POST", "/pair", Json{{"code", code}}.dump());
    }
    std::string wrong_code() const {
        return pairing->code() == "000000" ? "000001" : "000000";
    }
    void unmapped() {
        manager.tick_all(0);
        manager.tick_all(0);
        const auto path = (std::filesystem::path(AGENTLUO_TEST_MODULE_DIR) / "libmod_pairing.so").string();
        void* mapped = ::dlopen(path.c_str(), RTLD_NOW | RTLD_NOLOAD);
        EXPECT_EQ(mapped, nullptr);
        if (mapped)
            ::dlclose(mapped);
    }
};
TEST_F(Pairing, LoadRegisterQrUnloadAndFutureRetainsDso) {
    load();
    ASSERT_TRUE(pairing);
    EXPECT_TRUE(services.contains(IPairingService::kServiceId));
    const auto code = pairing->code();
    ASSERT_EQ(code.size(), 6u);
    EXPECT_TRUE(std::all_of(code.begin(), code.end(), [](unsigned char c) {
        return std::isdigit(c) != 0;
    }));
    EXPECT_FALSE(pairing->paired());
    const auto status = pairing->status();
    EXPECT_TRUE(status.value("running", false));
    const auto qr = status.at("qr").get<std::string>();
    ASSERT_TRUE(qr.starts_with("data:image/svg+xml;base64,"));
    ASSERT_TRUE(status.at("qr_size").is_number_integer());
    const int side = status.at("qr_size").get<int>();
    ASSERT_GT(side, 0);
    ASSERT_EQ(side, 29); // Version 3, excluding the four-module quiet zone.
    ASSERT_TRUE(status.at("qr_matrix").is_array());
    const auto rows = status.at("qr_matrix").get<std::vector<std::string>>();
    ASSERT_EQ(rows.size(), static_cast<std::size_t>(side));
    for (const auto& row : rows) {
        ASSERT_EQ(row.size(), rows.size());
        EXPECT_EQ(row.find_first_not_of("01"), std::string::npos);
    }
    const auto payload = decode_qr(qr, rows);
    EXPECT_EQ(payload, pairing->url());
    EXPECT_EQ(payload, "http://" + host() + "/pair");
    EXPECT_EQ(payload.find(code), std::string::npos);
    auto pending = pairing->pair(code, {});
    ASSERT_EQ(pending.wait_for(100ms), std::future_status::ready);
    const auto rotated = pairing->status();
    EXPECT_NE(rotated.at("code"), code);
    EXPECT_EQ(rotated.at("qr"), qr);
    EXPECT_EQ(rotated.at("qr_matrix"), status.at("qr_matrix"));
    ASSERT_TRUE(manager.unload_module("pairing"));
    EXPECT_FALSE(services.contains(IPairingService::kServiceId));
    EXPECT_FALSE(pairing->paired());
    EXPECT_TRUE(pairing->url().empty());
    EXPECT_TRUE(pairing->code().empty());
    EXPECT_FALSE(pairing->status().value("running", true));
    EXPECT_TRUE(pairing->status().value("qr", std::string{}).empty());
    EXPECT_EQ(pairing->status().at("qr_size"), 0);
    EXPECT_EQ(pairing->status().at("qr_matrix"), Json::array());
    EXPECT_THROW(pairing->pair(code, {}).get(), std::runtime_error);
    pairing.reset(); // 仅 pending 就会保留销毁其打包共享状态所需的代码。
    const auto path = (std::filesystem::path(AGENTLUO_TEST_MODULE_DIR) / "libmod_pairing.so").string();
    void* mapped = ::dlopen(path.c_str(), RTLD_NOW | RTLD_NOLOAD);
    EXPECT_NE(mapped, nullptr);
    if (mapped)
        ::dlclose(mapped);
    pending = std::future<Json>{};
    unmapped();
    load();
    ASSERT_TRUE(pairing);
    EXPECT_FALSE(pairing->paired());
}
TEST_F(Pairing, UnauthorizedWrongCorrectSingleUseTokenAndSafeStatus) {
    load();
    ASSERT_TRUE(pairing);
    EXPECT_EQ(request("GET", "/pair").status, 200);
    for (const auto* path : {"/", "/api/status", "/missing"})
        EXPECT_EQ(request("GET", path).status, 401);
    EXPECT_EQ(pair_code(wrong_code()).status, 401);
    const auto code = pairing->code();
    const auto paired = pair_code(code);
    ASSERT_EQ(paired.status, 200);
    const auto token = paired.json().at("token").get<std::string>();
    ASSERT_EQ(token.size(), 64u);
    EXPECT_TRUE(pairing->paired());
    EXPECT_NE(pairing->code(), code);
    EXPECT_EQ(pair_code(code).status, 401);
    EXPECT_EQ(request("GET", "/api/status").status, 401);
    EXPECT_EQ(request("GET", "/api/status", {}, "arbitrary-token").status, 401);
    const auto status = request("GET", "/api/status", {}, token);
    ASSERT_EQ(status.status, 200);
    EXPECT_EQ(status.json(), (Json{{"device", {{"service", "pairing"}, {"running", true}, {"paired", true}}}}));
    EXPECT_EQ(status.body.find(token), std::string::npos);
    EXPECT_EQ(status.body.find(code), std::string::npos);
    EXPECT_EQ(pairing->status().dump().find(token), std::string::npos);
    EXPECT_NE(status.raw.find("Cache-Control: no-store"), std::string::npos);
    EXPECT_EQ(request("GET", "/", {}, token).status, 200);
    EXPECT_EQ(request("GET", "/missing", {}, token).status, 404);
}
TEST_F(Pairing, ExpiryRotatesWithoutLocalReadAndSessionExpires) {
    load({{"code_ttl_seconds", 1}, {"session_ttl_seconds", 1}});
    ASSERT_TRUE(pairing);
    const auto old = pairing->code();
    std::this_thread::sleep_for(1150ms);
    EXPECT_EQ(pair_code(old).status, 401); // 拒绝发生前不读取本地状态/配对码。
    const auto paired = pair_code(pairing->code());
    ASSERT_EQ(paired.status, 200);
    const auto token = paired.json().at("token").get<std::string>();
    ASSERT_EQ(request("GET", "/api/status", {}, token).status, 200);
    std::this_thread::sleep_for(1150ms);
    EXPECT_EQ(request("GET", "/api/status", {}, token).status, 401);
    EXPECT_FALSE(pairing->paired());
}
TEST_F(Pairing, GlobalAttemptBudgetAndCallerTokenCannotFixSession) {
    load();
    ASSERT_TRUE(pairing);
    EXPECT_THROW(pairing->pair(pairing->code(), std::string(64, 'a')).get(), std::runtime_error);
    EXPECT_FALSE(pairing->paired());
    for (int i = 0; i < 4; ++i)
        EXPECT_EQ(pair_code(wrong_code()).status, 401);
    EXPECT_EQ(pair_code(pairing->code()).status, 429);
    EXPECT_FALSE(pairing->paired());
    EXPECT_THROW(pairing->pair(pairing->code(), {}).get(), std::runtime_error);
}
TEST_F(Pairing, RenewalRevokesPreviousTokenAndReloadRevokesAllTokens) {
    load();
    ASSERT_TRUE(pairing);
    const auto first = pairing->pair(pairing->code(), {}).get();
    const auto old = first.at("token").get<std::string>();
    const auto next = pairing->pair(pairing->code(), old).get();
    const auto token = next.at("token").get<std::string>();
    EXPECT_NE(old, token);
    EXPECT_EQ(request("GET", "/api/status", {}, old).status, 401);
    EXPECT_EQ(request("GET", "/api/status", {}, token).status, 200);
    ASSERT_TRUE(manager.unload_module("pairing"));
    pairing.reset();
    load();
    ASSERT_TRUE(pairing);
    EXPECT_EQ(request("GET", "/api/status", {}, token).status, 401);
    EXPECT_FALSE(pairing->paired());
}
TEST_F(Pairing, OversizeLineHeadersBodyAndAmbiguousFramingCloseConnection) {
    load();
    ASSERT_TRUE(pairing);
    const std::string prefix = "POST /pair HTTP/1.1\r\nHost: " + host() + "\r\n";
    const std::vector<std::string> bad{"GET /" + std::string(9000, 'x') + " HTTP/1.1\r\n\r\n",
                                       "GET /" + std::string(9000, 'x'),
                                       prefix + "X-Large: " + std::string(66000, 'x') + "\r\n\r\n",
                                       prefix + "X-Large: " + std::string(66000, 'x'),
                                       prefix + "Content-Length: 1048577\r\n\r\n",
                                       prefix + "Content-Length: 0\r\nContent-Length: 1\r\n\r\nx",
                                       prefix + "Transfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
                                       prefix + "Content-Length: -1\r\n\r\n",
                                       prefix + "Content-Length: 99999999999999999999999999\r\n\r\n"};
    for (const auto& wire : bad) {
        EXPECT_EQ(raw(wire).status, 0);
        EXPECT_EQ(request("GET", "/pair").status, 200);
    }
    const auto fragmented = raw("GET /pair HTTP/1.1\r\nHost: " + host() + "\r\n\r\n", 1);
    EXPECT_EQ(fragmented.status, 200);
}
TEST_F(Pairing, RejectsCrossOriginDnsRebindingAndMalformedJson) {
    load();
    ASSERT_TRUE(pairing);
    EXPECT_EQ(raw("GET /pair HTTP/1.1\r\nHost: attacker.invalid:" + std::to_string(port) + "\r\n\r\n").status, 403);
    EXPECT_EQ(
        request("POST", "/pair", Json{{"code", pairing->code()}}.dump(), {}, "Origin: http://evil.invalid\r\n").status,
        403);
    EXPECT_EQ(request("GET", "/pair", {}, {}, "Sec-Fetch-Site: cross-site\r\n").status, 403);
    EXPECT_EQ(request("POST", "/pair", "{").status, 400);
    EXPECT_EQ(request("POST", "/pair", R"({"code":123456})").status, 400);
    EXPECT_EQ(raw("POST /pair HTTP/1.1\r\nHost: " + host() + "\r\nContent-Length: 11\r\n\r\ncode=123456").status, 400);
    EXPECT_FALSE(pairing->paired());
}
TEST_F(Pairing, PortConflictAndInvalidConfigurationLeaveNoService) {
    Socket occupied(::socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0));
    sockaddr_in address{};
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    ASSERT_EQ(::bind(occupied.fd, reinterpret_cast<sockaddr*>(&address), sizeof(address)), 0);
    ASSERT_EQ(::listen(occupied.fd, 1), 0);
    socklen_t size = sizeof(address);
    ASSERT_EQ(::getsockname(occupied.fd, reinterpret_cast<sockaddr*>(&address), &size), 0);
    EXPECT_FALSE(
        manager.load_module({"pairing", {}, agentluo::encode_module_config({{"bind_address", "127.0.0.1"}, {"port", ntohs(address.sin_port)}})}));
    EXPECT_NE(manager.last_error().find("pairing bind failed"), std::string::npos);
    EXPECT_FALSE(services.contains(IPairingService::kServiceId));
    EXPECT_TRUE(manager.list_modules().empty());
    for (const auto& config : std::vector<Json>{{{"port", 65536}},
                                                {{"code_ttl_seconds", 0}},
                                                {{"session_ttl_seconds", 0}},
                                                {{"bind_address", "8.8.8.8"}},
                                                {{"advertise_address", "evil.invalid"}}}) {
        EXPECT_FALSE(manager.load_module({"pairing", {}, agentluo::encode_module_config(config)}));
        EXPECT_FALSE(manager.last_error().empty());
        EXPECT_FALSE(services.contains(IPairingService::kServiceId));
        EXPECT_TRUE(manager.list_modules().empty());
    }
    unmapped();
}
TEST_F(Pairing, MissingAdvertisedLanHasEmptyUrlAndQr) {
    ASSERT_TRUE(manager.load_module({"pairing", {}, agentluo::encode_module_config({{"bind_address", "127.0.0.1"}, {"port", 0}, {"advertise_address", "192.168.50.77"}})}))
        << manager.last_error();
    pairing = services.find<IPairingService>();
    ASSERT_TRUE(pairing);
    EXPECT_TRUE(pairing->url().empty());
    EXPECT_TRUE(pairing->status().value("qr", std::string{}).empty());
    EXPECT_EQ(pairing->status().at("qr_size"), 0);
    EXPECT_EQ(pairing->status().at("qr_matrix"), Json::array());
    EXPECT_TRUE(pairing->status().value("running", false));
}
TEST_F(Pairing, StopClosesIncompleteConnectionsAndReleasesListener) {
    load();
    ASSERT_TRUE(pairing);
    Socket client(::socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0));
    sockaddr_in address{};
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    address.sin_port = htons(static_cast<std::uint16_t>(port));
    ASSERT_EQ(::connect(client.fd, reinterpret_cast<sockaddr*>(&address), sizeof(address)), 0);
    const std::string partial = "POST /pair HTTP/1.1\r\nHost: " + host() + "\r\nContent-Length: 100\r\n\r\n{";
    ASSERT_GT(::send(client.fd, partial.data(), partial.size(), MSG_NOSIGNAL), 0);
    const auto start = std::chrono::steady_clock::now();
    ASSERT_TRUE(manager.unload_module("pairing"));
    EXPECT_LT(std::chrono::steady_clock::now() - start, 1s);
    pollfd closed{client.fd, POLLIN, 0};
    ASSERT_GT(::poll(&closed, 1, 1000), 0);
    char byte;
    EXPECT_LE(::recv(client.fd, &byte, 1, 0), 0);
    Socket replacement(::socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0));
    int reuse = 1;
    ASSERT_EQ(::setsockopt(replacement.fd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse)), 0);
    EXPECT_EQ(::bind(replacement.fd, reinterpret_cast<sockaddr*>(&address), sizeof(address)), 0);
}
#if AGENTLUO_TEST_PAIRING_GUI
TEST_F(Pairing, GuiSnapshotPairingActionsAndMissingService) {
    ASSERT_TRUE(manager.load_module({"display_sdl2", {}, agentluo::encode_module_config({{"headless_test", true}})})) << manager.last_error();
    ASSERT_TRUE(manager.load_module({"ui_shell"})) << manager.last_error();
    auto gui = services.find<IUiActionService>();
    ASSERT_TRUE(gui);
    EXPECT_EQ(gui->snapshot().at("pairing"), Json::object());
    load();
    ASSERT_TRUE(pairing);
    manager.tick_all(0.016);
    auto status = gui->snapshot().at("pairing");
    EXPECT_EQ(status.at("qr_size"),29);
    EXPECT_EQ(status.at("qr_matrix"),pairing->status().at("qr_matrix"));
    EXPECT_TRUE(status.at("code_expires_in").is_number_integer());
    EXPECT_EQ(status.at("url").get<std::string>(), pairing->url());
    EXPECT_EQ(status.at("code").get<std::string>(), pairing->code());
    EXPECT_FALSE(status.at("paired").get<bool>());
    auto future = gui->submit("pairing.status");
    ASSERT_EQ(future.wait_for(3s), std::future_status::ready);
    EXPECT_EQ(future.get().at("url").get<std::string>(), pairing->url());
    auto paired = gui->submit("pairing.pair", {{"code", pairing->code()}});
    ASSERT_EQ(paired.wait_for(3s), std::future_status::ready);
    EXPECT_TRUE(paired.get().at("paired").get<bool>());
    manager.tick_all(0.016);
    const auto refreshed = gui->snapshot().at("pairing");
    EXPECT_TRUE(refreshed.at("paired").get<bool>());
    EXPECT_NE(refreshed.at("code"),status.at("code"));
    EXPECT_EQ(refreshed.at("qr_matrix"),status.at("qr_matrix"));
    ASSERT_TRUE(manager.unload_module("pairing"));
    manager.tick_all(0.016);
    EXPECT_EQ(gui->snapshot().at("pairing"), Json::object());
    auto missing = gui->submit("pairing.status");
    ASSERT_EQ(missing.wait_for(3s), std::future_status::ready);
    EXPECT_THROW(missing.get(), std::runtime_error);
}
#endif
}
