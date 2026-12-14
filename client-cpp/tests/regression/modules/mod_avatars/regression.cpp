/**
 * 独立 HTTP 屏障回归：旧账号响应、304 令牌和上传结果不得越过身份切换提交。
 */
#include <agentluo/contracts/avatars.hpp>
#include <agentluo/contracts/json.hpp>
#include <stdexcept>
#include <string>
#include "auth/test_auth.hpp"
#include "module.cpp"
#include <agentluo/support/storage_utils.hpp>
#include <ixwebsocket/IXHttpServer.h>
#include <ixwebsocket/IXNetSystem.h>
#include "regression_check.hpp"
#include <condition_variable>
#include <iostream>

int main() {
    using namespace agentluo;
    using avatars_detail::Avatars;
    ix::initNetSystem();
    std::mutex mutex;
    std::condition_variable barrier;
    bool armed{}, entered{}, released{};
    bool invalid_token{};
    int status = 200;
    ix::HttpServer server(0, "127.0.0.1");
    server.setOnConnectionCallback([&](const auto& request, const auto&) {
        const bool account_a = request->uri.find("account-a") != std::string::npos;
        const Json body{{"revision", "1"},
                        {"user", account_a ? Json{{"url", "private-a"}} : Json{}},
                        {"agent", nullptr},
                        {"sync_token", "sync"}};
        std::unique_lock lock(mutex);
        if (armed) {
            armed = false;
            entered = true;
            barrier.notify_all();
            if (!barrier.wait_for(lock, std::chrono::seconds(10), [&] {
                    return released;
                }))
                throw std::runtime_error("response barrier timeout");
        }
        return std::make_shared<ix::HttpResponse>(
            status,
            "OK",
            ix::HttpErrorCode::Ok,
            ix::WebSocketHttpHeaders{
                {"Content-Type", "application/json"},
                {"x-avatar-token", invalid_token ? std::string(avatars_detail::kTokenBytes + 1, 'x') : "new-sync"}},
            status == 304 ? std::string{} : body.dump());
    });
    REGRESSION_CHECK(server.listen().first);
    server.start();
    auto session = std::make_shared<auth_session::State>();
    auto auth =
        std::make_shared<auth_session::TestAuth>("http://127.0.0.1:" + std::to_string(server.getPort()), session);
    EventBus events;
    std::atomic<int> updated{};
    auto subscription = events.subscribe<AvatarsUpdatedEvent>([&](const auto&) {
        ++updated;
    });
    const auto root =
        std::filesystem::temp_directory_path() / ("avatar-regression-" + std::to_string(server.getPort()));
    for (int mode = 0; mode < 3; ++mode) {
        auth->select("account-a");
        const auto directory = root / std::to_string(mode);
        Avatars avatars(auth, session, events, {{"data_dir", directory.string()}, {"timeout_ms", 15000}});
        REGRESSION_CHECK(avatars.sync_avatars(true).get().user.at("url") == "private-a");
        std::map<std::filesystem::path, std::string> before;
        for (const auto& entry : std::filesystem::directory_iterator(directory))
            before.emplace(entry.path(), storage::read(entry.path()));
        {
            std::lock_guard lock(mutex);
            armed = true;
            entered = released = false;
            status = mode == 1 ? 304 : 200;
        }
        auto pending =
            mode == 2 ? avatars.upload_avatar("user", "data:image/png;base64,eA==") : avatars.sync_avatars(mode == 0);
        {
            std::unique_lock lock(mutex);
            REGRESSION_CHECK(barrier.wait_for(lock, std::chrono::seconds(5), [&] {
                return entered;
            }));
        }
        auth->select("account-b");
        if (mode == 1)
            auth->select("account-a"); // 同账号重新进入也不能接受前一代响应。
        {
            std::lock_guard lock(mutex);
            released = true;
        }
        barrier.notify_all();
        bool rejected = false;
        try {
            pending.get();
        } catch (const std::runtime_error&) {
            rejected = true;
        }
        REGRESSION_CHECK(rejected && updated == 0);
        for (const auto& [path, bytes] : before)
            REGRESSION_CHECK(storage::read(path) == bytes);
        avatars.stop();
        {
            std::lock_guard lock(mutex);
            status = 200;
        }
    }
    // 正常身份下，过长 304 token 也必须在修改内存/缓存前拒绝。
    auth->select("account-a");
    const auto directory = root / "token-capacity";
    Avatars avatars(auth, session, events, {{"data_dir", directory.string()}, {"timeout_ms", 2000}});
    REGRESSION_CHECK(avatars.sync_avatars(true).get().user.at("url") == "private-a");
    std::map<std::filesystem::path, std::string> before;
    for (const auto& entry : std::filesystem::directory_iterator(directory))
        before.emplace(entry.path(), storage::read(entry.path()));
    {
        std::lock_guard lock(mutex);
        status = 304;
        invalid_token = true;
    }
    bool capacity_rejected{};
    try {
        avatars.sync_avatars(false).get();
    } catch (const http::CapacityError&) {
        capacity_rejected = true;
    }
    REGRESSION_CHECK(capacity_rejected && updated == 0);
    for (const auto& [path, bytes] : before)
        REGRESSION_CHECK(storage::read(path) == bytes);
    {
        std::lock_guard lock(mutex);
        invalid_token = false;
    }
    auto retained = avatars.sync_avatars(false).get();
    REGRESSION_CHECK(retained.not_modified && retained.user.at("url") == "private-a");
    avatars.stop();
    server.stop();
    std::cout << "avatar commit barrier regression: PASS\n";
}
