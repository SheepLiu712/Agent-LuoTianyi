/**
 * 仅供模块独立回归使用的可控认证服务，支持不访问网络的身份切换和冷启动刷新。
 */
#pragma once
#include <stdexcept>
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/json.hpp>
#include <future>
#include <optional>
#include <string>
#include <utility>
#include <agentluo/support/auth/session.hpp>
#include <agentluo/support/async_service.hpp>

namespace agentluo::auth_session {
class TestAuth final : public IAuthService {
    mutable std::mutex mutex_;
    std::optional<AuthTokens> tokens_;
    std::string server_;
    std::shared_ptr<State> session_;
    ServiceExecutor executor_;

  public:
    TestAuth(std::string server, std::shared_ptr<State> session)
        : server_(std::move(server)), session_(std::move(session)) {
    }
    void select(std::string user) {
        std::unique_lock session_lock(session_->mutex);
        std::lock_guard lock(mutex_);
        ++session_->generation;
        tokens_ = user.empty() ? std::optional<AuthTokens>{} : AuthTokens{"login-" + user, "message-" + user, user};
        session_->refresh_allowed = !user.empty();
    }
    std::optional<AuthTokens> tokens() const override {
        std::lock_guard lock(mutex_);
        return tokens_;
    }
    std::string server_url() const override {
        return server_;
    }
    std::future<AuthTokens> login(std::string, std::string, std::string) override {
        throw std::logic_error("unused");
    }
    std::future<AuthTokens> auto_login(std::string, std::string) override {
        throw std::logic_error("unused");
    }
    std::shared_future<AuthTokens> refresh_message_token(std::string) override {
        return executor_
            .submit([this] {
                std::lock_guard lock(mutex_);
                if (!tokens_)
                    tokens_ = AuthTokens{"login-account-a", "message-account-a", "account-a"};
                return *tokens_;
            })
            .share();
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
        select({});
    }
};
} // 命名空间 agentluo::auth_session
