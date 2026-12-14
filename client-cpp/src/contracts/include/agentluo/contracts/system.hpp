#pragma once
#include <agentluo/contracts/json.hpp>
#include <string>

namespace agentluo {
struct ConnectionStateEvent {
    static constexpr const char* kEventId = "agentluo.connection_state.v1";
    std::string channel, state, detail;
};

struct SensorEvent {
    static constexpr const char* kEventId = "agentluo.sensor.v1";
    std::string kind;
    Json payload = Json::object();
};

struct TouchEvent {
    static constexpr const char* kEventId = "agentluo.touch.v1";
    std::string region, action;
    float x{}, y{};
};

struct SystemAlertEvent {
    static constexpr const char* kEventId = "agentluo.system_alert.v1";
    std::string level, code, message;
};

// 仅用于标记本地 IPC 网关是否存在的契约。命令仍使用 EventBus
// 动作或 NDJSON RPC；此标记绝不跨模块 ABI 暴露套接字。
class ILocalIpcService {
  public:
    static constexpr const char* kServiceId = "agentluo.local_ipc.v1";
    virtual ~ILocalIpcService() = default;
};
}
