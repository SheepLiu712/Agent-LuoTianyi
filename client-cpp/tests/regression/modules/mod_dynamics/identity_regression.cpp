// Standalone Linux regression for stale queued requests, events and late 401 responses.
#include "auth/test_auth.hpp"
#include "module.cpp"
#include <ixwebsocket/IXHttpServer.h>
#include <ixwebsocket/IXNetSystem.h>
#include "regression_check.hpp"
#include <condition_variable>
#include <iostream>

int main() {
    using namespace agentluo;
    using namespace std::chrono_literals;
    ix::initNetSystem();
    std::mutex mutex;
    std::condition_variable barrier;
    bool entered{}, released{}, reject_once{};
    std::atomic<unsigned> requests{}, events{};
    ix::HttpServer server(0, "127.0.0.1");
    server.setOnConnectionCallback([&](const auto& request, const auto&) {
        std::unique_lock lock(mutex);
        ++requests;
        REGRESSION_CHECK(request->headers.at("Authorization") == "Bearer message-account-a");
        if (request->method == "POST") {
            const Json body = Json::parse(request->body);
            REGRESSION_CHECK(body.at("username") == "account-a" && body.at("token") == "message-account-a");
        } else {
            REGRESSION_CHECK(request->uri.find("?username=account-a") != std::string::npos);
        }
        entered = true;
        barrier.notify_all();
        REGRESSION_CHECK(barrier.wait_for(lock, 5s, [&] { return released; }));
        const auto status = std::exchange(reject_once, false) ? 401 : 200;
        const Json item{{"id", "1"}, {"dynamic_id", "post"}, {"content", "private-a"}};
        const Json result{{"items", Json::array({item})}, {"item", item}, {"has_unread", true}};
        return std::make_shared<ix::HttpResponse>(status, "OK", ix::HttpErrorCode::Ok,
            ix::WebSocketHttpHeaders{{"Content-Type", "application/json"}}, result.dump());
    });
    REGRESSION_CHECK(server.listen().first);
    server.start();
    auto session = std::make_shared<auth_session::State>();
    auto auth = std::make_shared<auth_session::TestAuth>(
        "http://127.0.0.1:" + std::to_string(server.getPort()), session);
    EventBus bus;
    auto subscription = bus.subscribe<DynamicsUnreadEvent>([&](const auto&) { ++events; });
    dynamics_detail::Dynamics service(auth, session, bus, Json::object());
    auto rejected = [](auto& future) {
        REGRESSION_CHECK(future.wait_for(5s) == std::future_status::ready);
        try {
            future.get();
            REGRESSION_CHECK(false);
        } catch (const std::runtime_error& error) {
            REGRESSION_CHECK(std::string(error.what()) == "authentication identity changed");
        }
    };
    auto switched = [&](auto enqueue, bool unauthorized = false) {
        auth->select("account-a");
        const auto before = requests.load();
        {
            std::lock_guard lock(mutex);
            entered = released = false;
            reject_once = unauthorized;
        }
        auto active = service.get_unread();
        {
            std::unique_lock lock(mutex);
            REGRESSION_CHECK(barrier.wait_for(lock, 5s, [&] { return entered; }));
        }
        auto pending = enqueue();
        auth->select("account-b");
        if (unauthorized)
            auth->select("account-a");
        { std::lock_guard lock(mutex); released = true; }
        barrier.notify_all();
        rejected(active);
        rejected(pending);
        REGRESSION_CHECK(requests == before + 1 && events == 0);
    };
    switched([&] { return service.list_dynamics(10, {}); });
    switched([&] { return service.create_dynamic("private-a"); }, true);
    switched([&] { return service.list_comments("post", 10, {}); });
    switched([&] { return service.create_comment("post", "private-a", {}); });
    switched([&] { return service.mark_read(Json::object()); });
    switched([&] { return service.get_unread(); });
    auth->select("account-a");
    const auto before = requests.load();
    { std::lock_guard lock(mutex); reject_once = true; }
    REGRESSION_CHECK(service.create_dynamic("private-a").get().id == "1");
    REGRESSION_CHECK(requests == before + 2);
    REGRESSION_CHECK(service.list_dynamics(20, {}).get().at("items").size() == 1);
    REGRESSION_CHECK(service.create_comment("post", "private-a", {}).get().dynamic_id == "post");
    REGRESSION_CHECK(service.list_comments("post", 20, {}).get().at("items").size() == 1);
    service.mark_read(Json::object()).get();
    REGRESSION_CHECK(service.get_unread().get().has_unread && events == 1);
    service.stop();
    server.stop();
    std::cout << "dynamics identity regression: PASS\n";
}
