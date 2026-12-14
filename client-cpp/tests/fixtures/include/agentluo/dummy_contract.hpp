/**
 * 依赖基础类型，声明内核模块加载测试使用的 dummy 服务与事件契约。
 */
#pragma once
namespace agentluo {
class IDummyService {
  public:
    static constexpr const char* kServiceId = "agentluo.dummy.v1";
    virtual ~IDummyService() = default;
    virtual int add(int a, int b) = 0;
    virtual int event_count() const = 0;
};
struct DummyRequest {
    static constexpr const char* kEventId = "agentluo.dummy.request.v1";
    int value{};
};
struct DummyResponse {
    static constexpr const char* kEventId = "agentluo.dummy.response.v1";
    int value{};
};
}
