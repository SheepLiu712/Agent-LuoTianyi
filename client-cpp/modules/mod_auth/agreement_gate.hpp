#pragma once

#include "auth_http.hpp"
#include "credentials.hpp"
#include <agentluo/contracts/auth.hpp>
#include <optional>
#include <stdexcept>
#include <string>
#include <utility>

namespace agentluo::auth_detail {
class AgreementGate {
    struct Pending {
        LoginCredential login;
        std::string version;
    };
    std::optional<Pending> pending_;

  public:
    static Json policy(AuthHttp& http) {
        return http.get("/auth/agreement/policy");
    }
    static AgreementDocument document(AuthHttp& http) {
        auto body = http.get("/auth/agreement");
        auto content = body.contains("content") ? body.at("content").get<std::string>() : body.dump();
        return {body.at("version"), std::move(content), body.value("content_sha256", ""), std::move(body)};
    }

    void remember(LoginCredential login, const ProtocolError& error) {
        if (error.status == 403 && error.code == "AGREEMENT_REQUIRED") {
            capacity::field(error.body, "agreement_version", 256);
            pending_ = Pending{std::move(login), error.agreement_version};
        }
    }
    void clear() {
        pending_.reset();
    }
    void accepted(const Json& credential, LoginCredential& login) {
        if (pending_ && credential.at("kind") == "auto_login" &&
            credential.value("username", "") == pending_->login.username &&
            credential.at("token") == pending_->login.token)
            login = std::move(pending_->login);
        clear();
    }
    void complete(Json& body) const {
        if (!pending_)
            throw std::invalid_argument("no pending auto-login agreement");
        if (!pending_->version.empty() && body.value("agreement_version", "") != pending_->version)
            throw std::invalid_argument("pending agreement version changed");
        body["credential"] = {{"kind", "auto_login"}, {"username", pending_->login.username},
                              {"token", pending_->login.token}};
    }
    static void accept(AuthHttp& http, Json& body) {
        auto& credential = body.at("credential");
        if (credential.at("kind") == "password")
            http.post_password("/auth/agreement/accept", body, credential.at("password"));
        else
            http.post("/auth/agreement/accept", body);
    }
};
} // namespace agentluo::auth_detail
