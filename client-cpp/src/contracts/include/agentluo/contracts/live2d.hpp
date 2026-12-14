#pragma once
#include <cstdint>
#include <string>

namespace agentluo {
struct AgentStateEvent {
    static constexpr const char* kEventId = "agentluo.agent_state.v1";
    std::string state;
};

struct ExpressionEvent {
    static constexpr const char* kEventId = "agentluo.expression.v1";
    std::string expression, uuid;
};

struct Live2DStatus {
    std::string backend{"stub"}, expression_id{"normal"};
    bool auto_blink{true};
    float mouth_open{};
    std::string last_motion;
    bool transparent{true};
    // 已完成的渲染层调用次数；headless_test 统计逻辑帧。
    std::uint64_t rendered_frames{};
    bool degraded{false};
    std::string degraded_reason;
};

class ILive2DService {
  public:
    static constexpr const char* kServiceId = "agentluo.live2d.v1";
    virtual ~ILive2DService() = default;
    virtual void set_expression(const std::string& server_expression_name) = 0;
    virtual void trigger_motion(const std::string& motion_name) = 0;
    virtual void set_mouth_open(float value) = 0;
    virtual void set_transparent_background(bool transparent) = 0;
    // 在所有者线程调用。原点位于左上角；无效/越界坐标返回空字符串。
    // 将输入分发委托给 IDisplayHost，包括浮层捕获。
    virtual std::string simulate_click(float norm_x, float norm_y) = 0;
    virtual Live2DStatus status() const = 0;
};
}
