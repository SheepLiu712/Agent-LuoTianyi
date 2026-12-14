#pragma once
#include "transfer_validation.hpp"
#include <agentluo/support/atomic_file.hpp>
#include <agentluo/support/auth/authorized_request.hpp>
#include <agentluo/support/http_stream.hpp>

namespace agentluo::data_transfer_detail {
constexpr http::ResponseLimits kExportResponseLimits{.body_bytes = kMaximumExportBytes};

class TransferHttp {
    std::shared_ptr<IAuthService> auth_;
    std::shared_ptr<auth_session::State> session_;
    long timeout_ms_;
    std::string ca_file_;
    std::atomic<bool> cancelled_{};

    template <class Send> http::Response stream(const auth_session::Snapshot& snapshot, Send send) {
        const auto tokens = auth_session::credentials(*auth_, session_, snapshot);
        try {
            auto response = send(tokens.message_token);
            if (response.status != 401)
                return response;
        } catch (const http::CapacityError& error) {
            if (error.status != 401)
                throw;
        }
        if (cancelled_)
            throw http::TransportError("request cancelled");
        const auto refreshed = auth_session::refresh(*auth_, session_, snapshot, tokens.message_token);
        return send(refreshed.message_token);
    }

  public:
    TransferHttp(std::shared_ptr<IAuthService> auth, std::shared_ptr<auth_session::State> session, const Json& config)
        : auth_(std::move(auth)), session_(std::move(session)),
          timeout_ms_(std::clamp(config.value("timeout_ms", 60000L), 100L, 300000L)),
          ca_file_(config.value("ca_file", std::string{})) {}

    void cancel() { cancelled_ = true; }

    Json post(const auth_session::Snapshot& snapshot, const std::string& path, const Json& body) {
        return auth_session::authorized(*auth_, session_, snapshot, "POST", path, body,
                                        timeout_ms_, ca_file_, &cancelled_).checked();
    }

    void download(const auth_session::Snapshot& snapshot, const std::string& path, const std::string& output) {
        auto response = stream(snapshot, [&](const std::string& token) {
            // 每次尝试独立创建临时文件，只有当前身份的完整成功响应才能替换目标。
            AtomicFile file(output);
            auto result = http::stream_request("GET", snapshot.server + path, {}, {}, token, timeout_ms_,
                                               [&](auto bytes) { file.write(bytes); },
                                               &cancelled_, ca_file_, kExportResponseLimits);
            if (result.status >= 200 && result.status < 300) {
                auto lock = auth_session::guard(*auth_, session_, snapshot);
                if (cancelled_)
                    throw http::TransportError("request cancelled");
                file.commit();
            }
            return result;
        });
        if (response.status < 200 || response.status >= 300)
            response.checked();
    }

    ImportPreview preview(const auth_session::Snapshot& snapshot, const std::string& format,
                          const std::string& scope, const std::string& character, const std::vector<std::byte>& bytes) {
        const auto path = "/user/data/import/preview?source_format=" + http::encode(format) +
                          "&scope=" + http::encode(scope) + "&character_id=" + http::encode(character);
        const std::string_view payload(reinterpret_cast<const char*>(bytes.data()), bytes.size());
        auto response = stream(snapshot, [&](const std::string& token) {
            return http::stream_request("POST", snapshot.server + path, payload, "application/octet-stream",
                                        token, timeout_ms_, {}, &cancelled_, ca_file_);
        });
        auto body = response.checked();
        auto id = body.at("preview_id").get<std::string>();
        check_identifier(id);
        ImportPreview result{std::move(id), std::move(body.at("counts")), std::move(body.at("warnings"))};
        auto lock = auth_session::guard(*auth_, session_, snapshot);
        return result;
    }
};
} // namespace agentluo::data_transfer_detail
