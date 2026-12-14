#pragma once
#include "validation.hpp"
#include <agentluo/support/auth/authorized_request.hpp>
#include <algorithm>
#include <atomic>
#include <vector>

namespace agentluo::avatars_detail {
class AvatarHttp {
    std::shared_ptr<IAuthService> auth_;
    std::shared_ptr<auth_session::State> session_;
    long timeout_ms_;
    std::string ca_file_;
    const std::atomic<bool>& cancelled_;

    http::Response request(const auth_session::Snapshot& snapshot,
                           const std::string& method,
                           const std::string& path,
                           const Json& body,
                           const std::vector<std::string>& headers = {},
                           const std::string& token = {}) {
        {
            auto lock = auth_session::guard(*auth_, session_, snapshot);
        }
        const auto perform = [&](const std::string& bearer) {
            return http::request(method,
                                 snapshot.server + path,
                                 body,
                                 bearer,
                                 timeout_ms_,
                                 headers,
                                 ca_file_,
                                 kAvatarResponseLimits,
                                 &cancelled_);
        };
        http::Response response;
        try {
            response = perform(token.empty() ? snapshot.tokens.message_token : token);
        } catch (const http::CapacityError& error) {
            if (error.status != 401 && !(error.status == 403 && !token.empty()))
                throw;
            // 错误正文已经被丢弃，只用状态驱动既有令牌回退，绝不使用截断 JSON。
            response.status = error.status;
        }
        if (response.status == 401 && token.empty()) {
            const auto refreshed = auth_session::refresh(*auth_, session_, snapshot, snapshot.tokens.message_token);
            check_string(refreshed.message_token, kMetadataBytes);
            response = perform(refreshed.message_token);
        }
        return response;
    }

  public:
    AvatarHttp(std::shared_ptr<IAuthService> auth, std::shared_ptr<auth_session::State> session, const Json& config,
               const std::atomic<bool>& cancelled)
        : auth_(std::move(auth)), session_(std::move(session)),
          timeout_ms_(std::clamp(config.value("timeout_ms", kDefaultTimeoutMs), kMinimumTimeoutMs, kMaximumTimeoutMs)),
          ca_file_(config.value("ca_file", std::string{})), cancelled_(cancelled) {}

    http::Response fetch(const auth_session::Snapshot& snapshot, bool force,
                         const std::string& revision, const std::string& sync_token) {
        std::vector<std::string> headers;
        if (!force && !revision.empty())
            headers.push_back("If-None-Match: \"" + revision + "\"");
        const auto path = "/avatars?username=" + http::encode(snapshot.tokens.user_id);
        auto response = request(snapshot, "GET", path, nullptr, headers, sync_token);
        if ((response.status == 401 || response.status == 403) && !sync_token.empty())
            response = request(snapshot, "GET", path, nullptr, headers);
        return response;
    }

    http::Response upload(const auth_session::Snapshot& snapshot, const std::string& side, Json data) {
        Json payload = Json::object();
        payload["image"] = std::move(data);
        const auto path = "/avatars/" + side + "?username=" + http::encode(snapshot.tokens.user_id);
        return request(snapshot, "PUT", path, payload);
    }
};
} // namespace agentluo::avatars_detail
