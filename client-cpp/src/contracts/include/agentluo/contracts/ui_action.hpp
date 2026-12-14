#pragma once
#include <agentluo/contracts/json.hpp>
#include <future>
#include <string>

namespace agentluo {
// UI、IPC 和无窗口集成测试使用
// 完全相同的动作。submit 绝不等待网络/音频工作；软依赖缺失
// 或 shell 停止时，future 可能失败。
// 保留的服务句柄在 stop 后不再执行操作：snapshot 仍可读取；
// submit 返回失败的 future。释放句柄与 future 后才允许 dlclose。
class IUiActionService {
  public:
    static constexpr const char* kServiceId = "agentluo.ui_action.v1";
    virtual ~IUiActionService() = default;
    virtual std::future<Json> submit(std::string action, Json args = Json::object()) = 0;
    virtual Json snapshot() const = 0;
};
}
