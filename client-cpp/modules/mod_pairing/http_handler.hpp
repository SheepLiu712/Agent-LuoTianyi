/**
 * 依赖私有 HTTP、网络与会话组件，执行 Host/Origin 校验、配对认证与状态路由。
 */
#pragma once

#include <agentluo/contracts/json.hpp>
#include <string>
#include <utility>
#include <arpa/inet.h>
#include <cstdint>
#include <memory>
#include "http.hpp"
#include "pair_page.hpp"
#include "secrets.hpp"
#include "network.hpp"
#include "state.hpp"

namespace agentluo::pairing_detail {
class PairingHttpHandler {
    std::shared_ptr<PairingState> state_;
    int port_;
    std::uint32_t bound_;
    bool valid_host(const HttpRequest& request) const {
        const auto found = request.headers_.find("host");
        if (found == request.headers_.end())
            return false;
        const auto suffix = ":" + std::to_string(port_);
        const auto& host = found->second;
        if (!host.ends_with(suffix))
            return false;
        in_addr address{};
        const auto text = host.substr(0, host.size() - suffix.size());
        if (::inet_pton(AF_INET, text.c_str(), &address) != 1)
            return false;
        if (!PairingNetwork{}.has_assigned_address(address.s_addr) || (bound_ && bound_ != address.s_addr))
            return false;
        if (!is_loopback_address(address.s_addr) && !is_private_address(address.s_addr))
            return false;
        if (const auto origin = request.headers_.find("origin");
            origin != request.headers_.end() && origin->second != "http://" + host)
            return false;
        const auto site = request.headers_.find("sec-fetch-site");
        return site == request.headers_.end() || site->second != "cross-site";
    }

  public:
    PairingHttpHandler(std::shared_ptr<PairingState> state, int port, std::uint32_t bound)
        : state_(std::move(state)), port_(port), bound_(bound) {
    }

    std::string dispatch(const HttpRequest& request) {
        if (!valid_host(request))
            return response(403, R"({"error":"invalid host or origin"})");
        if (request.method_ == "GET" && request.path_ == "/pair")
            return response(200, kPairPage, "text/html");
        if (request.method_ == "POST" && request.path_ == "/pair") {
            try {
                const auto type = request.headers_.find("content-type");
                if (type == request.headers_.end() ||
                    lowercase(trim(type->second.substr(0, type->second.find(';')))) != "application/json")
                    return response(400, R"({"error":"application/json required"})");
                auto data = Json::parse(request.body_);
                if (!data.is_object() || !data.contains("code") || !data["code"].is_string() ||
                    (data.contains("token") && !data["token"].is_string()))
                    return response(400, R"({"error":"string code and optional token required"})");
                const auto code = data["code"].get<std::string>(), token = data.value("token", std::string{});
                if (code.size() != kPairingCodeDigits || token.size() > kSecretTokenBytes * 2)
                    throw PairingError(401, "invalid pairing credentials");
                return response(200, state_->pair(code, token).dump());
            } catch (const PairingError& error) {
                return response(error.status_, Json{{"error", error.what()}}.dump());
            } catch (const Json::exception&) {
                return response(400, R"({"error":"invalid pairing JSON"})");
            }
        }
        const auto auth = request.headers_.find("authorization");
        if (auth == request.headers_.end() || !auth->second.starts_with("Bearer ") ||
            !state_->authorized(auth->second.substr(7)))
            return response(401, R"({"error":"local session required"})");
        if (request.method_ == "GET" && request.path_ == "/")
            return response(200,
                            "<!doctype html><title>Device</title><h1>Device management</h1>"
                            "<a href=\"/pair\">Pair another session</a>",
                            "text/html");
        if (request.method_ == "GET" && request.path_ == "/api/status") {
            // 仅返回明确允许的字段，避免泄露配对码、二维码、身份与凭据。
            const auto status = state_->status();
            return response(
                200,
                Json{{"device", {{"service", "pairing"}, {"running", status["running"]}, {"paired", status["paired"]}}}}
                    .dump());
        }
        return response(404, R"({"error":"not found"})");
    }
};
} // namespace agentluo::pairing_detail
