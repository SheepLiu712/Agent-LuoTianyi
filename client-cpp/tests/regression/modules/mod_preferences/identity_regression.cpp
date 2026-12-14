// Standalone Linux regression; includes the real module and an in-process HTTP server.
#include <agentluo/contracts/preferences.hpp>
#include <agentluo/contracts/json.hpp>
#include <future>
#include <string>
#include <utility>
#include <vector>
#include "auth/test_auth.hpp"
#include "module.cpp"
#include <ixwebsocket/IXHttpServer.h>
#include <ixwebsocket/IXNetSystem.h>
#include "regression_check.hpp"
#include <condition_variable>
#include <iostream>

int main() {
    using namespace agentluo;
    using preferences_detail::Preferences;
    using namespace std::chrono_literals;
    ix::initNetSystem();
    std::mutex mutex;
    std::condition_variable barrier;
    bool armed{}, entered{}, released{};
    bool reject_once{};
    std::vector<std::pair<std::string, Json>> requests;
    ix::HttpServer server(0, "127.0.0.1");
    server.setOnConnectionCallback([&](const auto& request, const auto&) {
        const Json body = Json::parse(request->body);
        REGRESSION_CHECK(request->headers.at("Authorization") == "Bearer " + body.at("token").get<std::string>());
        std::unique_lock lock(mutex);
        requests.emplace_back(request->uri, body);
        if (armed) {
            armed = false;
            entered = true;
            barrier.notify_all();
            REGRESSION_CHECK(barrier.wait_for(lock, 5s, [&] { return released; }));
        }
        const bool unauthorized = std::exchange(reject_once, false);
        return std::make_shared<ix::HttpResponse>(
            unauthorized ? 401 : 200, "OK", ix::HttpErrorCode::Ok,
            ix::WebSocketHttpHeaders{{"Content-Type", "application/json"}},
            (request->uri == "/preference/get" ? Json{{"preferences", {{"relationship", "friend"}}}}
                                              : Json{{"ok", true}}).dump());
    });
    REGRESSION_CHECK(server.listen().first);
    server.start();
    auto session = std::make_shared<auth_session::State>();
    auto auth = std::make_shared<auth_session::TestAuth>(
        "http://127.0.0.1:" + std::to_string(server.getPort()), session);
    EventBus events;
    std::atomic<int> updates{};
    auto subscription = events.subscribe<PreferencesUpdatedEvent>([&](const auto&) { ++updates; });
    Preferences preferences(auth, events, {{"timeout_ms", 10000}}, session);
    auto arm = [&] {
        std::lock_guard lock(mutex);
        armed = true;
        entered = released = false;
    };
    auto wait = [&] {
        std::unique_lock lock(mutex);
        REGRESSION_CHECK(barrier.wait_for(lock, 5s, [&] { return entered; }));
    };
    auto release = [&] {
        { std::lock_guard lock(mutex); released = true; }
        barrier.notify_all();
    };
    auto rejected = [](auto& future) {
        REGRESSION_CHECK(future.wait_for(5s) == std::future_status::ready);
        bool failed{};
        try { future.get(); } catch (const std::exception&) { failed = true; }
        REGRESSION_CHECK(failed);
    };

    // A response in flight and A overwrite queued behind it must not become B writes.
    auth->select("account-a");
    arm();
    auto fetching = preferences.fetch_preferences();
    wait();
    auto queued = preferences.overwrite_preferences({{"relationship", "private-a"}}, true);
    auth->select("account-b"); // HTTP must not hold the identity barrier.
    release();
    rejected(fetching);
    rejected(queued);
    REGRESSION_CHECK(updates == 0);
    { std::lock_guard lock(mutex); REGRESSION_CHECK(requests.size() == 1); }

    // Check/submit race: the in-flight write retains A credentials; no stale event.
    auth->select("account-a");
    preferences.fetch_preferences().get();
    arm();
    auto writing = preferences.overwrite_preferences({{"relationship", "private-a"}}, false);
    wait();
    auth->select("account-b");
    release();
    rejected(writing);
    REGRESSION_CHECK(updates == 0);
    {
        std::lock_guard lock(mutex);
        const auto& body = requests.back().second;
        REGRESSION_CHECK(body.at("username") == "account-a" && body.at("token") == "message-account-a");
    }

    // Same username after logout/login is a new generation, unlike refresh.
    auth->select("account-a");
    preferences.fetch_preferences().get();
    auth->select("account-a");
    auto stale_fetch = preferences.overwrite_preferences({{"relationship", "friend"}}, false);
    rejected(stale_fetch);
    preferences.fetch_preferences().get();
    auth->refresh_message_token("message-account-a").get();
    { std::lock_guard lock(mutex); reject_once = true; }
    preferences.overwrite_preferences({{"relationship", "friend"}}, false).get();
    REGRESSION_CHECK(updates == 1);
    preferences.stop();
    server.stop();
    std::cout << "preferences identity regression: PASS\n";
}
