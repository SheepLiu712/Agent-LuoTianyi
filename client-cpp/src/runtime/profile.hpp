/**
 * 依赖宿主选项、内核运行路径与 JSON，声明完成路径解析和模块配置注入的配置结果。
 */
#pragma once
#include "options.hpp"
#include <agentluo/kernel/module.hpp>
#include <agentluo/contracts/json.hpp>
namespace agentluo::runtime {
struct RuntimeProfile {
    nlohmann::json config;
    RuntimePaths paths;
    std::vector<ModuleSpec> specs;
};
RuntimeProfile load_profile(const RuntimeOptions& options);
}
