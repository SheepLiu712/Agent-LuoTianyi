/**
 * 依赖内核模块清单、设备健康服务与标准输出，保持宿主诊断和模块列表的既有展示格式。
 */
#include <agentluo/contracts/device_health.hpp>
#include <cstddef>
#include <string>
#include "profile.hpp"
#include "runtime.hpp"
#include <agentluo/kernel/module_manager.hpp>
#include <iostream>
#include <thread>
#ifndef _WIN32
#include <sys/utsname.h>
#endif
namespace agentluo::runtime {
void print_diagnostics(const ModuleManager& manager,
                       const ServiceRegistry& services,
                       const RuntimeProfile& profile,
                       bool diagnose) {
    const auto& paths = profile.paths;
    if (diagnose) {
        std::cout << "System: ";
#ifndef _WIN32
        utsname system{};
        if (::uname(&system) == 0)
            std::cout << system.sysname << ' ' << system.release << ' ' << system.machine;
        else
            std::cout << "POSIX";
#else
        std::cout << "Windows";
#endif
        std::cout << " | C++=" << __cplusplus << " | pointer_bits=" << sizeof(void*) * 8
                  << " | hardware_threads=" << std::thread::hardware_concurrency() << '\n';
        std::cout << "RuntimePaths: config=" << paths.config_dir << " data=" << paths.data_dir
                  << " cache=" << paths.cache_dir << " runtime=" << paths.runtime_dir << " modules=" << paths.module_dir
                  << " socket=" << paths.socket_path << " ca_file=" << paths.ca_file
                  << " server_url=" << paths.server_url_override << '\n';
        // 全局路径是缺省值；同时展示模块覆盖后的路径，避免把独立目录误报成全局目录。
        const auto& modules = profile.config.at("modules");
        for (const auto& item : modules) {
            if (!item.value("enabled", true))
                continue;
            const auto& config = item.at("config");
            std::cout << "ModulePaths: " << item.at("id").get<std::string>();
            for (const auto* key : {"data_dir", "cache_dir", "ca_file", "credentials_path", "disk_path"})
                if (config.contains(key))
                    std::cout << ' ' << key << '=' << config.at(key).get<std::string>();
            std::cout << '\n';
        }
    }
    for (const auto& info : manager.list_modules()) {
        std::cout << info.manifest.id << ' ' << info.manifest.version << ' ' << info.state;
        if (diagnose) {
            std::cout << " api=" << info.manifest.api_version << " provides=";
            for (std::size_t i = 0; i < info.manifest.provides_services.size(); ++i) {
                if (i)
                    std::cout << ',';
                std::cout << info.manifest.provides_services[i].service_id << '@'
                          << info.manifest.provides_services[i].interface_version;
            }
            std::cout << " degraded=";
            for (std::size_t i = 0; i < info.degraded_dependencies.size(); ++i) {
                if (i)
                    std::cout << ',';
                std::cout << info.degraded_dependencies[i];
            }
            if (!info.status_detail.empty())
                std::cout << " detail=" << info.status_detail;
        }
        std::cout << '\n';
    }
    if (diagnose) {
        if (auto health = services.find<agentluo::IDeviceHealthService>())
            std::cout << "DeviceHealth: " << health->snapshot_json().dump() << '\n';
    }
}
}
