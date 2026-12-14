#pragma once
#include "page_codec.hpp"
#include <agentluo/support/auth/authorized_request.hpp>
#include <algorithm>

namespace agentluo::dynamics_detail {
constexpr http::ResponseLimits kResponseLimits{kResponseBytes, kResponseBytes};

inline Json checked_response(http::Response response) {
    std::size_t nodes = 0;
    auto value = Json::parse(response.bytes, [&](int depth, Json::parse_event_t, Json&) {
        if (depth > 16 || ++nodes > 4096)
            throw std::length_error("dynamics response structure limit");
        return true;
    }, false);
    if (value.is_discarded())
        value = Json{{"detail", std::move(response.bytes)}};
    json_bytes(value, kStructureBytes);
    if (response.status < 200 || response.status >= 300)
        throw ProtocolError(response.status, std::move(value));
    return value;
}

inline std::string comments_path(const std::string& dynamic_id) {
    return "/dynamics/" + http::encode(dynamic_id) + "/comments";
}

// 每个任务只借用准入时捕获的身份，查询参数、正文与地址共用同一快照。
struct DynamicsHttp {
    IAuthService& auth;
    const std::shared_ptr<auth_session::State>& session;
    const auth_session::Snapshot& snapshot;
    long timeout_ms;
    const std::string& ca_file;

    Json get(std::string path, const std::string& query = {}) const {
        path += "?username=" + http::encode(snapshot.tokens.user_id) + query;
        return checked_response(auth_session::authorized(auth, session, snapshot, "GET", path, nullptr,
                                                         timeout_ms, ca_file, nullptr, kResponseLimits));
    }

    Json page(const std::string& path, std::size_t limit, const std::string& cursor) const {
        const auto count = std::clamp<std::size_t>(limit, 1, kMaximumPageLimit);
        return get(path, "&limit=" + std::to_string(count) + "&cursor=" + http::encode(cursor));
    }

    Json post(const std::string& path, Json body) const {
        auto tokens = auth_session::credentials(auth, session, snapshot);
        body["username"] = snapshot.tokens.user_id;
        const auto send = [&] {
            body["token"] = tokens.message_token;
            return http::request("POST", snapshot.server + path, body, tokens.message_token,
                                 timeout_ms, {}, ca_file, kResponseLimits);
        };
        http::Response response;
        try {
            response = send();
        } catch (const http::CapacityError& error) {
            if (error.status != 401)
                throw;
            response.status = 401;
        }
        if (response.status == 401) {
            tokens = auth_session::refresh(auth, session, snapshot, tokens.message_token);
            response = send();
        }
        return checked_response(std::move(response));
    }
};
} // namespace agentluo::dynamics_detail
