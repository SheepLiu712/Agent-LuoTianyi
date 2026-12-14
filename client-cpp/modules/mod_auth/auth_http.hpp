#pragma once

#include "capacity.hpp"
#include "password_crypto.hpp"
#include <agentluo/contracts/base.hpp>
#include <agentluo/support/http_client.hpp>
#include <string>
#include <utility>

namespace agentluo::auth_detail {
// Only the serial worker changes endpoints or uses the cached public key.
class AuthHttp {
    std::string server_;
    long timeout_ms_;
    std::string ca_file_;
    PasswordCrypto crypto_;

  public:
    explicit AuthHttp(const Json& config)
        : timeout_ms_(config.value("timeout_ms", 10000L)), ca_file_(config.value("ca_file", std::string{})) {
    }
    const std::string& server_url() const {
        return server_;
    }
    void select_server(std::string server) {
        if (server != server_) {
            crypto_.invalidate();
            server_ = std::move(server);
        }
    }
    Json get(const std::string& path) {
        auto response = http::request("GET", server_url() + path, nullptr, {}, timeout_ms_,
                                      {"Cache-Control: no-cache"}, ca_file_, response_limits());
        return checked_response(response);
    }
    static http::ResponseLimits response_limits() {
        http::ResponseLimits limits;
        limits.body_bytes = limits.buffered_bytes = capacity::kResultDumpBytes;
        return limits;
    }
    static Json checked_response(const http::Response& response) {
        auto result = capacity::parse_result(response.bytes);
        if (response.status < 200 || response.status >= 300)
            throw ProtocolError(response.status, result);
        return result;
    }
    Json post(const std::string& path, const Json& body) {
        // Password encryption may grow a previously validated request.
        capacity::dump_limit(body, capacity::kJsonDumpBytes);
        auto response = http::request("POST", server_url() + path, body, {}, timeout_ms_, {}, ca_file_, response_limits());
        try {
            return checked_response(response);
        } catch (const ProtocolError& error) {
            if (error.status == 403 && error.code == "AGREEMENT_REQUIRED" && error.agreement_version.empty()) {
                auto error_body = error.body;
                error_body["agreement_version"] = get("/auth/agreement").at("version");
                throw ProtocolError(error.status, error_body);
            }
            throw;
        }
    }

    // The reference points to the top-level password or the nested agreement password.
    Json post_password(const std::string& path, Json& body, Json& field) {
        const auto password = field.get<std::string>();
        for (int attempt = 0;; ++attempt) {
            if (!crypto_.has_key())
                crypto_.load(get("/auth/public_key"));
            field = crypto_.encrypt(password);
            try {
                return post(path, body);
            } catch (const ProtocolError& error) {
                if (error.code != "PASSWORD_DECRYPT_FAILED")
                    throw;
                crypto_.invalidate();
                if (attempt != 0)
                    throw;
            }
        }
    }
};
} // namespace agentluo::auth_detail
