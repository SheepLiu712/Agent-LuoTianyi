#pragma once
#include <agentluo/contracts/json.hpp>
#include <future>
#include <string>

namespace agentluo {
class IPairingService {
  public:
    static constexpr const char* kServiceId = "agentluo.pairing.v1";
    virtual ~IPairingService() = default;
    // url 为空表示没有可用的局域网地址，或服务已停止。
    virtual std::string url() const = 0;
    virtual std::string code() const = 0; // 六位数字；会过期，成功使用后轮换。
    virtual bool paired() const = 0;
    // token 为空时开始配对；非空 token 必须是已有的本地会话。
    // 始终签发服务端生成的令牌，绝不采用调用者提供的 secret。
    virtual std::future<Json> pair(std::string code, std::string session_token) = 0;
    // 可信本地快照，包含配对码/二维码，但绝不包含会话令牌。
    virtual Json status() const = 0;
};
}
