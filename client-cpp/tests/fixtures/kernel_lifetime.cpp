/**
 * 独立隐藏符号测试 DSO，通过环境变量选择异常阶段，并记录异常、模块及动态库的析构顺序。
 */
#include <agentluo/dummy_contract.hpp>
#include <agentluo/contracts/abi.hpp>
AGENTLUO_EXPORT_CONTRACTS_ABI()
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <memory>

namespace {
void trace(const char* event) noexcept {
    const char* path = std::getenv("AGENTLUO_KERNEL_LIFETIME_TRACE");
    if (!path)
        return;
    if (auto* file = std::fopen(path, "ab")) {
        std::fprintf(file, "%s\n", event);
        std::fclose(file);
    }
}
bool mode(const char* value) noexcept {
    const char* current = std::getenv("AGENTLUO_KERNEL_LIFETIME_MODE");
    return current && std::strcmp(current, value) == 0;
}
struct Failure final : std::exception {
    ~Failure() override {
        trace("exception_destroyed");
    }
    const char* what() const noexcept override {
        return "custom DSO exception";
    }
};
struct NonStandardFailure {
    ~NonStandardFailure() {
        trace("exception_destroyed");
    }
};
class Service final : public agentluo::IDummyService {
  public:
    ~Service() override {
        trace("service_destroyed");
    }
    int add(int a, int b) override {
        return a + b;
    }
    int event_count() const override {
        return 0;
    }
};
class Module final : public agentluo::IModule {
  public:
    ~Module() override {
        trace("module_destroyed");
    }
    agentluo::ModuleManifest manifest() const override {
        if (mode("manifest"))
            throw Failure{};
        if (mode("manifest_nonstandard"))
            throw NonStandardFailure{};
        return {"kernel_lifetime"};
    }
    void init(agentluo::ModuleContext& ctx) override {
        trace("init");
        if (mode("init"))
            throw Failure{};
        ctx.services().register_service<agentluo::IDummyService>(std::make_shared<Service>());
    }
    void start() override {
        trace("start");
        if (mode("start"))
            throw Failure{};
    }
    void stop() override {
        trace("stop");
        if (mode("cleanup"))
            throw Failure{};
    }
    void shutdown() override {
        trace("shutdown");
        if (mode("cleanup"))
            throw Failure{};
    }
};
#if !defined(_WIN32)
__attribute__((destructor)) void unloaded() {
    trace("library_unloaded");
}
#endif
}
extern "C" AGENTLUO_MODULE_EXPORT int agentluo_module_api_version() {
    return AGENTLUO_MODULE_ABI_VERSION;
}
extern "C" AGENTLUO_MODULE_EXPORT const char* agentluo_module_abi_fingerprint() {
    static constexpr auto fingerprint = agentluo::detail::module_abi_fingerprint();
    return fingerprint.data();
}
extern "C" AGENTLUO_MODULE_EXPORT agentluo::IModule* agentluo_create_module() {
    if (mode("factory"))
        throw Failure{};
    if (mode("factory_nonstandard"))
        throw NonStandardFailure{};
    return new Module;
}
extern "C" AGENTLUO_MODULE_EXPORT void agentluo_destroy_module(agentluo::IModule* module) {
    delete module;
}
