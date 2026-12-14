/**
 * 独立认证回归：刷新响应与身份切换交错、旧令牌拒绝、加密凭证冷启动及注销。
 */
#include <agentluo/contracts/json.hpp>
#include <stdexcept>
#include <string>
#include "auth_service.hpp"
#include <ixwebsocket/IXHttpServer.h>
#include <ixwebsocket/IXNetSystem.h>
#include "regression_check.hpp"
#include <condition_variable>
#include <iostream>
#include <map>

using namespace agentluo;

static std::string test_public_key() {
    std::unique_ptr<EVP_PKEY, decltype(&EVP_PKEY_free)> key(EVP_RSA_gen(2048), EVP_PKEY_free);
    std::unique_ptr<BIO, decltype(&BIO_free)> output(BIO_new(BIO_s_mem()), BIO_free);
    REGRESSION_CHECK(key && output && PEM_write_bio_PUBKEY(output.get(), key.get()) == 1);
    char* data{};
    const auto size = BIO_get_mem_data(output.get(), &data);
    return std::string(data, size);
}

int main() {
    ix::initNetSystem();
    std::mutex mutex;
    std::condition_variable barrier;
    bool hold{}, entered{}, released{};
    std::atomic<int> issued{};
    std::atomic<bool> require_agreement{};
    std::atomic<int> public_key_requests{};
    const auto public_key = test_public_key();
    std::map<std::string, int> password_attempts;
    ix::HttpServer server(0, "127.0.0.1");
    server.setOnConnectionCallback([&](const auto& request, const auto&) {
        auto respond = [](int status, const Json& data) {
            return std::make_shared<ix::HttpResponse>(status, status == 200 ? "OK" : "Error", ix::HttpErrorCode::Ok,
                ix::WebSocketHttpHeaders{{"Content-Type", "application/json"}}, data.dump());
        };
        const auto& path = request->uri;
        if (path == "/auth/public_key") {
            ++public_key_requests;
            return respond(200, {{"public_key", public_key}});
        }
        if (path == "/auth/agreement")
            return respond(200, {{"version", "v2"}});
        const auto body = Json::parse(request->body);
        std::unique_lock lock(mutex);
        if (path == "/auth/agreement/accept" && body.at("credential").at("kind") == "auto_login") {
            const auto& credential = body.at("credential");
            REGRESSION_CHECK(credential.at("username") == "account-b");
            REGRESSION_CHECK(credential.at("token") == "login-" + std::to_string(issued.load()));
            require_agreement = false;
            return respond(200, {{"accepted", true}});
        }
        if (path == "/auth/auto_login" && require_agreement)
            return respond(403, {{"code", "AGREEMENT_REQUIRED"}});
        if (path != "/auth/auto_login") {
            const auto& fields = body.contains("credential") ? body.at("credential") : body;
            REGRESSION_CHECK(fields.at(path == "/auth/reset_account" ? "new_password" : "password") != "test-password");
            if (++password_attempts[path] != 2)
                return respond(400, {{"code", "PASSWORD_DECRYPT_FAILED"}});
            if (path != "/auth/login")
                return respond(200, {{"ok", true}});
        }
        const auto user = body.at("username").template get<std::string>();
        if (hold) {
            hold = false;
            entered = true;
            barrier.notify_all();
            REGRESSION_CHECK(barrier.wait_for(lock, std::chrono::seconds(5), [&] {
                return released;
            }));
        }
        const auto suffix = std::to_string(++issued);
        const Json tokens{
            {"user_id", user}, {"login_token", "login-" + suffix}, {"message_token", "message-" + suffix}};
        return respond(200, tokens);
    });
    REGRESSION_CHECK(server.listen().first);
    server.start();
    const auto root = std::filesystem::temp_directory_path() / ("auth-regression-" + std::to_string(server.getPort()));
    const Json config{{"server_url", "http://127.0.0.1:" + std::to_string(server.getPort())},
                      {"data_dir", root.string()},
                      {"timeout_ms", 10000}};
    auto session = std::make_shared<auth_session::State>();
    auth_detail::AuthService auth(config, session);
    const auto first = auth.auto_login("account-a", "saved-a").get();
    const auto generation = session->generation.load();
    const auto rotated = auth.refresh_message_token(first.message_token).get();
    REGRESSION_CHECK(session->generation == generation && rotated.message_token != first.message_token);
    REGRESSION_CHECK(auth.refresh_message_token(first.message_token).get().message_token == rotated.message_token);
    {
        std::lock_guard lock(mutex);
        hold = true;
    }
    auto refresh = auth.refresh_message_token(rotated.message_token);
    {
        std::unique_lock lock(mutex);
        REGRESSION_CHECK(barrier.wait_for(lock, std::chrono::seconds(5), [&] {
            return entered;
        }));
    }
    auto switched = auth.auto_login("account-b", "saved-b");
    REGRESSION_CHECK(!auth.tokens());
    {
        std::lock_guard lock(mutex);
        released = true;
    }
    barrier.notify_all();
    bool rejected = false;
    try {
        refresh.get();
    } catch (const std::runtime_error&) {
        rejected = true;
    }
    REGRESSION_CHECK(rejected);
    REGRESSION_CHECK(switched.get().user_id == "account-b");
    rejected = false;
    try {
        auth.refresh_message_token(rotated.message_token).get();
    } catch (const std::runtime_error&) {
        rejected = true;
    }
    REGRESSION_CHECK(rejected);
    const auto bytes = storage::read(root / "credentials.enc");
    REGRESSION_CHECK(bytes.starts_with("ALC1") && bytes.find("account-b") == std::string::npos);
    auth.stop();
    auto cold_session = std::make_shared<auth_session::State>();
    auth_detail::AuthService cold(config, cold_session);
    REGRESSION_CHECK(!cold.tokens() && cold_session->refresh_allowed);
    require_agreement = true;
    try {
        cold.refresh_message_token({}).get();
        REGRESSION_CHECK(false);
    } catch (const ProtocolError& error) {
        REGRESSION_CHECK(error.code == "AGREEMENT_REQUIRED" && error.agreement_version == "v2");
    }
    const Json acceptance{{"accepted", true}, {"agreement_version", "v2"}};
    cold.accept_agreement(acceptance).get();
    try {
        cold.accept_agreement(acceptance).get();
        REGRESSION_CHECK(false);
    } catch (const std::invalid_argument&) {
    }
    REGRESSION_CHECK(cold.refresh_message_token({}).get().user_id == "account-b");
    cold.logout();
    REGRESSION_CHECK(!cold.tokens() && !cold_session->refresh_allowed && !std::filesystem::exists(root / "credentials.enc"));
    cold.stop();
    for (const auto* setting : {"auto_login", "remember"}) {
        storage::atomic_write(root / "credentials.enc", bytes);
        auto disabled = config;
        disabled[setting] = false;
        auto state = std::make_shared<auth_session::State>();
        auth_detail::AuthService transient(disabled, state);
        REGRESSION_CHECK(!state->refresh_allowed && !std::filesystem::exists(root / "credentials.enc"));
        transient.auto_login("account-b", "in-memory").get();
        REGRESSION_CHECK(transient.refresh_message_token({}).get().user_id == "account-b");
        REGRESSION_CHECK(!std::filesystem::exists(root / "credentials.enc"));
        transient.stop();
    }
    auth_detail::AuthService passwords(config, std::make_shared<auth_session::State>());
    passwords.login(passwords.server_url(), "account-c", "test-password").get();
    passwords.register_account(Json{{"password", "test-password"}}).get();
    passwords.reset_account(Json{{"new_password", "test-password"}}).get();
    passwords.accept_agreement({{"credential", {{"kind", "password"}, {"password", "test-password"}}}}).get();
    REGRESSION_CHECK(public_key_requests == 5);
    try {
        passwords.login(passwords.server_url(), "account-c", "test-password").get();
        REGRESSION_CHECK(false);
    } catch (const ProtocolError& error) {
        REGRESSION_CHECK(error.code == "PASSWORD_DECRYPT_FAILED" && public_key_requests == 6);
    }
    passwords.logout();
    passwords.stop();
    server.stop();
    std::cout << "auth generation regression: PASS\n";
}
