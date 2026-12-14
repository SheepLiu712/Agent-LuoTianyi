/**
 * 依赖内核前置声明与 POSIX 信号类型，声明宿主诊断输出和自适应帧循环入口。
 */
#pragma once
#ifndef _WIN32
#include <signal.h>
#endif
namespace agentluo {
class ModuleManager;
class EventBus;
class ServiceRegistry;
struct RuntimePaths;
namespace runtime {
struct RuntimeProfile;
void print_diagnostics(const ModuleManager& manager,
                       const ServiceRegistry& services,
                       const RuntimeProfile& profile,
                       bool diagnose);
#ifndef _WIN32
void run_ticks(ModuleManager& manager, EventBus& events, const sigset_t& signals);
#endif
}
}
