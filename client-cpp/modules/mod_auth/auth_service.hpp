#pragma once

#include "agreement_gate.hpp"
#include "auth_http.hpp"
#include "capacity.hpp"
#include "credentials.hpp"
#include "token_refresh.hpp"
#include <agentluo/contracts/auth.hpp>
#include <agentluo/support/auth/session.hpp>
#include <cstdint>
#include <exception>
#include <future>
#include <memory>
#include <mutex>
#include <optional>
#include <stdexcept>
#include <string>
#include <type_traits>
#include <utility>

namespace agentluo::auth_detail {
class AuthService final : public IAuthService {
    mutable std::mutex mutex_;
    std::shared_ptr<auth_session::State> session_;
    AuthHttp http_;
    CredentialStore credentials_;
    LoginCredential login_;
    std::optional<AuthTokens> tokens_;
    AgreementGate gate_;
    TokenRefresh refresh_;
    capacity::Executor executor_;

    template <class Function>
    auto identity_request(Function function, std::size_t bytes = 0)
        -> std::future<std::invoke_result_t<Function, std::uint64_t>> {
        // Acquire the session barrier BEFORE admission: an old session holder
        // may await a refresh, which must not queue behind our generation gate.
        // Rejecting admission leaves the current identity intact.
        std::unique_lock session_lock(session_->mutex);
        std::promise<std::uint64_t> accepted;
        auto generation = accepted.get_future().share();
        auto result = executor_.submit([function = std::move(function), generation]() mutable {
            return function(generation.get());
        }, bytes);
        try {
            accepted.set_value(change_identity());
        } catch (...) {
            accepted.set_exception(std::current_exception());
        }
        return result;
    }

    std::uint64_t change_identity() {
        std::lock_guard lock(mutex_);
        ++session_->generation;
        tokens_.reset();
        refresh_.reset();
        gate_.clear();
        login_ = {};
        session_->refresh_allowed = false;
        return session_->generation;
    }

    void check_identity(std::uint64_t generation) const {
        if (generation != session_->generation)
            throw std::runtime_error("authentication identity changed");
    }

    AuthTokens commit(const Json& body, const std::string& username, std::uint64_t generation) {
        capacity::field(body, "login_token", capacity::kTokenBytes, true);
        capacity::field(body, "message_token", capacity::kTokenBytes, true);
        capacity::field(body, "user_id", capacity::kUsernameBytes);
        AuthTokens next{body.at("login_token"), body.at("message_token"), body.value("user_id", username)};
        if (next.login_token.empty() || next.message_token.empty())
            throw std::runtime_error("empty auth tokens");
        LoginCredential login{username, next.login_token};
        std::lock_guard lock(mutex_);
        check_identity(generation);
        credentials_.save(http_.server_url(), login);
        refresh_.record(next.message_token);
        login_ = std::move(login);
        tokens_ = next;
        gate_.clear();
        session_->refresh_allowed = true;
        return next;
    }

    AuthTokens resume(const LoginCredential& login, std::uint64_t generation) {
        check_identity(generation);
        Json reply;
        try {
            reply = http_.post("/auth/auto_login", {{"username", login.username}, {"token", login.token}});
        } catch (const ProtocolError& error) {
            std::lock_guard lock(mutex_);
            check_identity(generation);
            gate_.clear();
            gate_.remember(login, error);
            throw;
        }
        return commit(reply, login.username, generation);
    }

    AuthTokens rotate(std::uint64_t generation) {
        LoginCredential login;
        {
            std::lock_guard lock(mutex_);
            check_identity(generation);
            login = login_;
        }
        if (login.username.empty() || login.token.empty())
            throw std::runtime_error("no saved credentials");
        return resume(login, generation);
    }

  public:
    explicit AuthService(const Json& config, std::shared_ptr<auth_session::State> session)
        : session_(std::move(session)), http_(config), credentials_(config) {
        auto server = http::base(config.value("server_url", "http://127.0.0.1:18765"));
        capacity::string_bytes(server, capacity::kUrlBytes);
        login_ = credentials_.restore(server, config.contains("server_url"));
        http_.select_server(std::move(server));
        session_->refresh_allowed = !login_.username.empty() && !login_.token.empty();
    }
    void stop() {
        executor_.stop();
        std::lock_guard lock(mutex_);
        gate_.clear();
    }
    std::string server_url() const override {
        std::lock_guard lock(mutex_);
        return http_.server_url();
    }
    std::optional<AuthTokens> tokens() const override {
        std::lock_guard lock(mutex_);
        return tokens_;
    }
    std::future<AuthTokens> login(std::string url, std::string name, std::string password) override {
        const auto bytes = capacity::add(
            capacity::add(capacity::string_bytes(url, capacity::kUrlBytes),
                          capacity::string_bytes(name, capacity::kUsernameBytes)),
            capacity::string_bytes(password, capacity::kPasswordBytes));
        return identity_request(
            [this, url = std::move(url), name = std::move(name), password = std::move(password)](std::uint64_t generation) {
                {
                    std::lock_guard lock(mutex_);
                    check_identity(generation);
                    http_.select_server(http::base(url));
                }
                Json body{{"username", name}, {"password", password}, {"request_token", true}};
                return commit(http_.post_password("/auth/login", body, body.at("password")), name, generation);
            }, bytes);
    }
    std::future<AuthTokens> auto_login(std::string name, std::string token) override {
        const auto bytes = capacity::add(capacity::string_bytes(name, capacity::kUsernameBytes),
                                         capacity::string_bytes(token, capacity::kTokenBytes));
        LoginCredential login{std::move(name), std::move(token)};
        return identity_request([this, login = std::move(login)](std::uint64_t generation) {
            return resume(login, generation);
        }, bytes);
    }
    std::shared_future<AuthTokens> refresh_message_token(std::string rejected) override {
        capacity::string_bytes(rejected, capacity::kTokenBytes);
        std::lock_guard lock(mutex_);
        return refresh_.request(rejected, tokens_, executor_, [this, generation = session_->generation.load()] {
            return rotate(generation);
        });
    }
    std::future<Json> register_account(Json body) override {
        const auto bytes = capacity::validate_body(body, capacity::BodyKind::Register);
        return executor_.submit([this, body = std::move(body)]() mutable {
            return http_.post_password("/auth/register", body, body.at("password"));
        }, bytes);
    }
    std::future<Json> reset_account(Json body) override {
        const auto bytes = capacity::validate_body(body, capacity::BodyKind::Reset);
        return executor_.submit([this, body = std::move(body)]() mutable {
            return http_.post_password("/auth/reset_account", body, body.at("new_password"));
        }, bytes);
    }
    std::future<Json> get_agreement_policy() override {
        return executor_.submit([this] { return AgreementGate::policy(http_); });
    }
    std::future<AgreementDocument> agreement() override {
        return executor_.submit([this] { return AgreementGate::document(http_); });
    }
    std::future<void> accept_agreement(Json body) override {
        const auto bytes = capacity::validate_body(body, capacity::BodyKind::Acceptance);
        const auto generation = session_->generation.load();
        return executor_.submit([this, generation, body = std::move(body)]() mutable {
            {
                std::lock_guard lock(mutex_);
                check_identity(generation);
                if (!body.contains("credential")) {
                    gate_.complete(body);
                    capacity::validate_body(body, capacity::BodyKind::Acceptance);
                }
            }
            AgreementGate::accept(http_, body);
            std::lock_guard lock(mutex_);
            check_identity(generation);
            gate_.accepted(body.at("credential"), login_);
            session_->refresh_allowed = !login_.username.empty() && !login_.token.empty();
        }, bytes);
    }
    void logout() override {
        identity_request([this](std::uint64_t) { credentials_.clear(); }).get();
    }
};
} // namespace agentluo::auth_detail
