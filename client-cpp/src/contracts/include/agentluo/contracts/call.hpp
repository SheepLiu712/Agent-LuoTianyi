#pragma once
#include <agentluo/contracts/json.hpp>
#include <cstdint>
#include <future>
#include <string>

namespace agentluo {
struct CallState {
    enum Status {
        Idle,
        Preparing,
        Ringing,
        Active,
        Reconnecting,
        Ended
    };
    std::string call_id, state{"idle"}, reason;
    std::int64_t seq{};
    Json data = Json::object();
    Status status{Idle};
    bool operator==(Status value) const {
        return status == value;
    }
};

struct CallStateEvent {
    static constexpr const char* kEventId = "agentluo.call_state.v1";
    CallState call;
};

// 由 call 异步消费的本地控制，不扩展网络协议：
// mute 控制上行 PCM；barge_in 在本地终止当前下行流。
struct CallControlEvent {
    static constexpr const char* kEventId = "agentluo.call_control.v1";
    std::string action; // mute | barge_in
    bool value{};
};

class ICallService {
  public:
    static constexpr const char* kServiceId = "agentluo.call.v1";
    virtual ~ICallService() = default;
    virtual std::future<Json> check_capability(std::string character_id) = 0;
    // 控制操作将工作入队；通过 state()/CallStateEvent 观察完成情况。
    virtual void start_call(std::string character_id = "luotianyi") = 0;
    virtual void resume_call(std::string call_id = {}) = 0;
    virtual void hangup(std::string reason = "user_hangup") = 0;
    virtual CallState state() const = 0;
};
}
