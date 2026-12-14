#pragma once
#include <agentluo/contracts/json.hpp>
#include <future>
#include <optional>
#include <string>

namespace agentluo {
struct AuthTokens {
    std::string login_token, message_token, user_id;
};

struct AgreementDocument {
    std::string version, content, content_sha256;
    Json policy = Json::object();
};

// 网络操作返回 future；tick/render、音频及 EventBus 回调绝不能等待这些结果。
class IAuthService {
  public:
    static constexpr const char* kServiceId = "agentluo.auth.v1";
    virtual ~IAuthService() = default;
    virtual std::future<AuthTokens> login(std::string server_url, std::string username, std::string password) = 0;
    virtual std::future<AuthTokens> auto_login(std::string user_id, std::string login_token) = 0;
    // 传入被 HTTP 401 拒绝的令牌，使迟到的调用者也能共享同一次轮换。
    virtual std::shared_future<AuthTokens> refresh_message_token(std::string rejected_message_token = {}) = 0;
    virtual std::string server_url() const = 0;
    virtual std::future<Json> register_account(Json request) = 0;
    virtual std::future<Json> reset_account(Json request) = 0;
    virtual std::future<Json> get_agreement_policy() = 0;
    virtual std::future<AgreementDocument> agreement() = 0;
    virtual std::future<void> accept_agreement(Json acceptance) = 0;
    virtual std::optional<AuthTokens> tokens() const = 0;
    virtual void logout() = 0;
};

NLOHMANN_DEFINE_TYPE_NON_INTRUSIVE(AuthTokens, login_token, message_token, user_id)
}
