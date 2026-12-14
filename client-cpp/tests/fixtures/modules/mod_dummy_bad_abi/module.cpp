/**
 * 依赖内核模块契约，实现用于验证 ABI 版本拒绝路径的错误版本测试模块。
 */
#include <agentluo/kernel/module.hpp>
#include <stdexcept>
#if defined(AGENTLUO_DUMMY_MANIFEST_MISMATCH)
#include <agentluo/contracts/abi.hpp>
AGENTLUO_EXPORT_CONTRACTS_ABI()
#elif defined(AGENTLUO_DUMMY_BAD_CONTRACT)
extern "C" AGENTLUO_MODULE_EXPORT const char* agentluo_contracts_abi_fingerprint() {
    return "contract=5.0;json=1;jsonver=0.0.0";
}
#endif

#ifndef AGENTLUO_DUMMY_ABI_VERSION
#define AGENTLUO_DUMMY_ABI_VERSION 1
#endif

namespace {
class BadAbi final : public agentluo::IModule {
  public:
    agentluo::ModuleManifest manifest() const override {
#if defined(AGENTLUO_DUMMY_MANIFEST_MISMATCH)
        agentluo::ModuleManifest result{"dummy_bad_manifest"};
        result.api_version = AGENTLUO_MODULE_ABI_VERSION - 1;
        return result;
#else
        return {"dummy_bad_abi"};
#endif
    }
    void init(agentluo::ModuleContext&) override {
    }
    void start() override {
    }
    void stop() override {
    }
    void shutdown() override {
    }
};
}

extern "C" AGENTLUO_MODULE_EXPORT int agentluo_module_api_version() {
    return AGENTLUO_DUMMY_ABI_VERSION;
}
extern "C" AGENTLUO_MODULE_EXPORT const char* agentluo_module_abi_fingerprint() {
#if defined(AGENTLUO_DUMMY_MANIFEST_MISMATCH) || defined(AGENTLUO_DUMMY_BAD_CONTRACT)
    return agentluo::agentluo_expected_abi_fingerprint();
#else
    return "bad-abi-test";
#endif
}
extern "C" AGENTLUO_MODULE_EXPORT agentluo::IModule* agentluo_create_module() {
#if defined(AGENTLUO_DUMMY_MANIFEST_MISMATCH)
    return new BadAbi();
#else
    throw std::runtime_error("fixture factory must not execute");
#endif
}
extern "C" AGENTLUO_MODULE_EXPORT void agentluo_destroy_module(agentluo::IModule* module) {
    delete module;
}
