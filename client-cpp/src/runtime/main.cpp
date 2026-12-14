/**
 * 依赖宿主配置、诊断与帧循环入口以及内核，按原有顺序组织进程启动、模块加载和有序停机。
 */
#include "options.hpp"
#include <agentluo/contracts/abi.hpp>
#include "profile.hpp"
#include "runtime.hpp"
#include "control/control_provider.hpp"
#include <agentluo/kernel/logger.hpp>
#include <agentluo/kernel/module_manager.hpp>
#include <stdexcept>
#ifndef _WIN32
#include <pthread.h>
#endif
#if !AGENTLUO_DYNAMIC_MODULES
void agentluo_register_profile_modules(agentluo::ModuleManager&);
#endif
int main(int argc, char** argv) {
    try {
        const auto options = agentluo::runtime::parse_options(argc, argv);
#ifndef _WIN32
        // 在模块创建线程前阻塞信号；由普通线程执行 sigwait 和条件变量通知。
        sigset_t signals;
        sigemptyset(&signals);
        sigaddset(&signals, SIGINT);
        sigaddset(&signals, SIGTERM);
        if (pthread_sigmask(SIG_BLOCK, &signals, nullptr) != 0)
            throw std::runtime_error("pthread_sigmask failed");
#endif
        const auto profile = agentluo::runtime::load_profile(options);
        const auto& paths = profile.paths;
        agentluo::EventBus events;
        agentluo::ServiceRegistry services;
        agentluo::ModuleManager manager(events, services, paths.module_dir, agentluo::validate_contracts_abi);
        manager.set_runtime_paths(paths);
        agentluo::runtime::KernelControlProvider control(manager, services);
#if !AGENTLUO_DYNAMIC_MODULES
        agentluo_register_profile_modules(manager);
#endif
        if (const auto result = manager.load_modules(profile.specs); !result)
            throw std::runtime_error(result.detail);
        agentluo::runtime::print_diagnostics(manager, services, profile, options.diagnose);
        if (options.list || options.diagnose) {
            control.shutdown();
            manager.unload_all();
            return 0;
        }
#ifndef _WIN32
        agentluo::runtime::run_ticks(manager, events, signals);
#else
        throw std::runtime_error("the production host signal loop requires POSIX");
#endif
        control.shutdown();
        manager.unload_all();
        return 0;
    } catch (const std::exception& e) {
        agentluo::log(agentluo::LogLevel::Error, "host", e.what());
        return 1;
    }
}
