/**
 * 依赖 dummy 服务、事件总线与模块上下文，实现微内核依赖加载测试的提供模块。
 */
#include <agentluo/contracts/abi.hpp>
#include <agentluo/dummy_contract.hpp>
#include <agentluo/kernel/module.hpp>
#include <atomic>
namespace {
class DummyService final : public agentluo::IDummyService {
  public:
    std::atomic<int> events{};
    int add(int a, int b) override {
        return a + b;
    }
    int event_count() const override {
        return events.load();
    }
};
class DummyProvider final : public agentluo::IModule {
    agentluo::ModuleContext* context_{};
    std::shared_ptr<DummyService> service_;
    agentluo::EventBus::Subscription subscription_;

  public:
    agentluo::ModuleManifest manifest() const override {
        agentluo::ModuleManifest m{"dummy_provider"};
        m.provides_services.push_back({agentluo::IDummyService::kServiceId, 1});
        return m;
    }
    void init(agentluo::ModuleContext& c) override {
        context_ = &c;
        service_ = std::make_shared<DummyService>();
        c.services().register_service<agentluo::IDummyService>(service_);
        subscription_ = c.event_bus().subscribe<agentluo::DummyRequest>([this](const auto& event) {
            ++service_->events;
            context_->event_bus().publish(agentluo::DummyResponse{service_->add(event.value, 1)});
        });
    }
    void start() override {
    }
    void stop() override {
        subscription_.reset();
    }
    void shutdown() override {
        context_->services().unregister_service<agentluo::IDummyService>();
        service_.reset();
    }
};
}
#if AGENTLUO_DYNAMIC_MODULES
AGENTLUO_EXPORT_CONTRACT_MODULE(DummyProvider)
#else
extern "C" agentluo::IModule* agentluo_create_dummy_provider() {
    return new DummyProvider;
}
#endif
