// Standalone Linux regression for transfer admission, fixed credentials and late 401.
#include <agentluo/contracts/json.hpp>
#include <future>
#include <vector>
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
    using data_transfer_detail::DataTransfer;
    using namespace std::chrono_literals;
    ix::initNetSystem();
    std::mutex mutex;
    std::condition_variable barrier;
    bool armed{}, entered{}, released{};
    bool reject_once{};
    int status = 200;
    std::atomic<unsigned> requests{};
    std::vector<Json> resets;
    ix::HttpServer server(0, "127.0.0.1");
    server.setOnConnectionCallback([&](const auto& request, const auto&) {
        std::unique_lock lock(mutex);
        ++requests;
        REGRESSION_CHECK(request->headers.at("Authorization") == "Bearer message-account-a");
        if (request->uri == "/user/data/reset") {
            resets.push_back(Json::parse(request->body));
        }
        if (armed) {
            armed = false;
            entered = true;
            barrier.notify_all();
            REGRESSION_CHECK(barrier.wait_for(lock, 5s, [&] { return released; }));
        }
        const auto response_status = std::exchange(reject_once, false) ? 401 : status;
        Json body{{"ok", true}};
        if (request->uri.starts_with("/user/data/import/preview"))
            body = {{"preview_id", "preview-a"}, {"counts", Json::object()}, {"warnings", Json::array()}};
        if (request->uri == "/user/data/import/commit")
            body = {{"success", true}, {"committed", true}};
        return std::make_shared<ix::HttpResponse>(response_status, "OK", ix::HttpErrorCode::Ok,
            ix::WebSocketHttpHeaders{{"Content-Type", "application/json"}}, body.dump());
    });
    REGRESSION_CHECK(server.listen().first);
    server.start();
    auto session = std::make_shared<auth_session::State>();
    auto auth = std::make_shared<auth_session::TestAuth>(
        "http://127.0.0.1:" + std::to_string(server.getPort()), session);
    ServiceRegistry services;
    services.register_service<auth_session::State>(session);
    DataTransfer transfer(auth, services, {{"timeout_ms", 10000}});
    auto arm = [&](int response_status) {
        std::lock_guard lock(mutex);
        armed = true;
        entered = released = false;
        status = response_status;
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

    auth->select("account-a");
    arm(200);
    auto active = transfer.reset_user_data();
    wait();
    auto queued = transfer.reset_user_data();
    auth->select("account-b");
    release();
    rejected(active);
    rejected(queued);
    { std::lock_guard lock(mutex); REGRESSION_CHECK(resets.size() == 1 && resets[0].at("username") == "account-a"); }

    // An old 401 cannot start B refresh/retry, even if the user returns to A.
    auth->select("account-a");
    arm(401);
    auto unauthorized = transfer.reset_user_data();
    wait();
    auth->select("account-b");
    auth->select("account-a");
    release();
    rejected(unauthorized);
    { std::lock_guard lock(mutex); REGRESSION_CHECK(resets.size() == 2); status = 200; }
    REGRESSION_CHECK(transfer.reset_user_data().get().at("ok") == true);
    { std::lock_guard lock(mutex); reject_once = true; }
    const auto generation = session->generation.load();
    REGRESSION_CHECK(transfer.reset_user_data().get().at("ok") == true);
    REGRESSION_CHECK(session->generation == generation);
    { std::lock_guard lock(mutex); REGRESSION_CHECK(resets.size() == 5); }

    const auto output = (std::filesystem::temp_directory_path() /
                         ("transfer-regression-" + std::to_string(server.getPort()))).string();
    storage::atomic_write(output, "original");
    auto preview = [&] { return transfer.preview_import("auto", "all", "id", {std::byte{1}}); };
    auto commit = [&] { return transfer.commit_import("preview-a", "merge", false, false); };
    auto backup = [&] { return transfer.download_backup("backup-a", output); };
    auto export_data = [&] { return transfer.export_data("all", "zip", output); };
    auto switched = [&](auto start, auto enqueue, int response_status) {
        auth->select("account-a");
        const auto before = requests.load();
        arm(response_status);
        auto running = start();
        wait();
        auto pending = enqueue();
        auth->select("account-b");
        release();
        rejected(running);
        rejected(pending);
        REGRESSION_CHECK(requests == before + 1);
        REGRESSION_CHECK(storage::read(output) == "original");
    };
    switched(export_data, preview, 200);
    switched(preview, commit, 200);
    switched(commit, backup, 200);
    switched(backup, export_data, 200);
    switched(preview, backup, 401);
    auth->select("account-a");
    { std::lock_guard lock(mutex); status = 200; reject_once = true; }
    const auto before_retry = requests.load();
    backup().get();
    REGRESSION_CHECK(requests == before_retry + 2 && Json::parse(storage::read(output)).at("ok") == true);
    std::filesystem::remove(output);
    { std::lock_guard lock(mutex); reject_once = true; }
    REGRESSION_CHECK(preview().get().preview_id == "preview-a");
    REGRESSION_CHECK(requests == before_retry + 4);

    auto capacity_rejected = [](auto future) {
        try {
            future.get();
            REGRESSION_CHECK(false);
        } catch (const http::CapacityError&) {}
    };
    std::string reserved = "short";
    reserved.reserve(16384);
    capacity_rejected(transfer.export_data("all", "zip", std::move(reserved)));
    capacity_rejected(transfer.commit_import(std::string(2049, 'x'), "merge", false, false));
    capacity_rejected(transfer.download_backup("id", std::string(4097, 'x')));
    auto library = std::make_shared<int>(1);
    std::weak_ptr<int> lifetime = library;
    std::future<ImportPreview> failed;
    {
        ResourceScope scope({"data_transfer", library});
        DataTransfer temporary(auth, services, Json::object());
        failed = temporary.preview_import("auto", "all", "id", {});
    }
    library.reset();
    REGRESSION_CHECK(!lifetime.expired());
    rejected(failed);
    failed = {};
    REGRESSION_CHECK(lifetime.expired());
    transfer.stop();
    server.stop();
    std::cout << "data transfer identity regression: PASS\n";
}
