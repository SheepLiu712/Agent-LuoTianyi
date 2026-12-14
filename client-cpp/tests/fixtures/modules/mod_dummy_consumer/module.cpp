/**
 * 依赖 dummy 服务、事件总线与模块上下文，实现微内核依赖加载测试的消费模块。
 */
#include <agentluo/contracts/abi.hpp>
#include <agentluo/dummy_contract.hpp>
#include <agentluo/kernel/module.hpp>
#include <stdexcept>
namespace {
class DummyConsumer final : public agentluo::IModule {
    agentluo::ModuleContext* context_{};
    std::shared_ptr<agentluo::IDummyService> service_;

  public:
    agentluo::ModuleManifest manifest() const override {
        agentluo::ModuleManifest m{"dummy_consumer"};
        m.requires_mods = {"dummy_provider"};
        m.service_dependencies.push_back({agentluo::IDummyService::kServiceId, 1, true});
        return m;
    }
    void init(agentluo::ModuleContext& c) override {
        context_ = &c;
        service_ = c.services().find<agentluo::IDummyService>();
        if (!service_ || service_->add(20, 22) != 42)
            throw std::runtime_error("cross-module service unavailable");
    }
    void start() override {
        context_->event_bus().publish(agentluo::DummyRequest{41});
    }
    void stop() override {
    }
    void shutdown() override {
        service_.reset();
    }
};
}
#if AGENTLUO_DYNAMIC_MODULES
AGENTLUO_EXPORT_CONTRACT_MODULE(DummyConsumer)
#else
extern "C" agentluo::IModule* agentluo_create_dummy_consumer() {
    return new DummyConsumer;
}
#endif
