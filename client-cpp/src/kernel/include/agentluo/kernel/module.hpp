#pragma once
#include <agentluo/kernel/event_bus.hpp>
#include <agentluo/kernel/service_registry.hpp>
#include <agentluo/kernel/owner_dispatcher.hpp>
#include <array>
#include <climits>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <string_view>
#include <string>
#include <utility>
#include <vector>
namespace agentluo {
#define AGENTLUO_MODULE_ABI_VERSION 5
inline constexpr int kModuleAbiVersion = AGENTLUO_MODULE_ABI_VERSION;
struct ModuleConfig {
    std::string payload;
};
struct ModuleSpec {
    std::string id;
    std::string path;
    ModuleConfig config;
    bool enabled{true};
};
struct ServiceDescriptor {
    std::string service_id;
    int interface_version{1};
};
struct ServiceDependency {
    std::string service_id;
    int min_version{1};
    bool required{true};
};
struct RuntimePaths {
    std::string config_dir, data_dir, cache_dir, runtime_dir, module_dir;
    std::string socket_path, ca_file, server_url_override;
};
struct ModuleManifest {
    std::string id;
    std::string version{"0.1.0"};
    int api_version{AGENTLUO_MODULE_ABI_VERSION};
    std::vector<std::string> requires_mods;
    std::vector<std::string> optional_mods;
    bool needs_main_thread_tick{false};
    std::vector<ServiceDescriptor> provides_services;
    std::vector<ServiceDependency> service_dependencies;
};
class ModuleContext {
  public:
    ModuleContext(EventBus&, ServiceRegistry&, ModuleConfig, std::shared_ptr<OwnerDispatcher>, RuntimePaths);
    std::shared_ptr<OwnerDispatcher> owner_dispatcher() const { return dispatcher_; }
    EventBus& event_bus() const {
        return events_;
    }
    ServiceRegistry& services() const {
        return services_;
    }
    std::string_view config() const noexcept {
        return config_.payload;
    }
    const RuntimePaths& paths() const {
        return paths_;
    }

  private:
    EventBus& events_;
    ServiceRegistry& services_;
    ModuleConfig config_;
    RuntimePaths paths_;
    std::shared_ptr<OwnerDispatcher> dispatcher_;
};
class IModule {
  public:
    virtual ~IModule() = default;
    virtual ModuleManifest manifest() const = 0;
    virtual void init(ModuleContext&) = 0;
    virtual void start() = 0;
    virtual void tick(double) {
    }
    // 返回前必须等待工作线程静默并释放资源。
    virtual void stop() = 0;
    virtual void shutdown() = 0;
};
// 在每个 DSO 中独立编译此代码。常量初始化和普通
// char 缓冲区可避免 DSO 局部 std::string 析构器阻碍 dlclose。
namespace detail {
template<class Build> consteval auto abi_fingerprint(Build build) {
    constexpr std::size_t kFingerprintCapacity = 384;
    std::array<char, kFingerprintCapacity> result{};
    std::size_t pos = 0;
    auto append_character = [&](char value) {
        // consteval 下越界使编译失败，始终为末尾 NUL 保留一个字节。
        if (pos >= result.size() - 1)
            throw "module ABI fingerprint exceeds fixed buffer capacity";
        result[pos++] = value;
    };
    auto append_text = [&](const char* value) {
        while (*value)
            append_character(*value++);
    };
    auto append_number = [&](std::size_t value) {
        char digits[std::numeric_limits<std::size_t>::digits10 + 1]{};
        std::size_t count = 0;
        do {
            digits[count++] = static_cast<char>('0' + value % 10);
            value /= 10;
        } while (value);
        while (count)
            append_character(digits[--count]);
    };
    build(append_text, append_number);
    return result;
}
consteval auto module_abi_fingerprint() {
    return abi_fingerprint([](auto append_text, auto append_number) {
        append_text("abi=");
        append_number(kModuleAbiVersion);
        append_text(";cpp=");
        append_number(__cplusplus);
        append_text(";ptr=");
        append_number(sizeof(void*) * CHAR_BIT);
        append_text(";manifest=");
        append_number(sizeof(ModuleManifest));
        append_text(";context=");
        append_number(sizeof(ModuleContext));
        append_text(";string=");
        append_number(sizeof(std::string));
        append_text(";identity=");
        append_number(sizeof(ResourceIdentity));
        append_text(";spec=");
        append_number(sizeof(ModuleSpec));
#ifdef _GLIBCXX_USE_CXX11_ABI
        append_text(";cxx11abi=");
        append_number(_GLIBCXX_USE_CXX11_ABI);
#endif
#ifdef _GLIBCXX_DEBUG
        append_text(";glibcxx_debug=1");
#endif
#ifdef _LIBCPP_ABI_VERSION
        append_text(";libcppabi=");
        append_number(_LIBCPP_ABI_VERSION);
#endif
    });
}
}
inline const char* agentluo_expected_abi_fingerprint() noexcept {
    static constexpr auto fingerprint = detail::module_abi_fingerprint();
    return fingerprint.data();
}
}
#if defined(_WIN32)
#define AGENTLUO_MODULE_EXPORT __declspec(dllexport)
#else
#define AGENTLUO_MODULE_EXPORT __attribute__((visibility("default")))
#endif
#define AGENTLUO_EXPORT_MODULE(ClassName)                                                                              \
    extern "C" AGENTLUO_MODULE_EXPORT int agentluo_module_api_version() {                                              \
        return AGENTLUO_MODULE_ABI_VERSION;                                                                            \
    }                                                                                                                  \
    extern "C" AGENTLUO_MODULE_EXPORT const char* agentluo_module_abi_fingerprint() {                                  \
        static constexpr auto fp = agentluo::detail::module_abi_fingerprint();                                         \
        return fp.data();                                                                                              \
    }                                                                                                                  \
    extern "C" AGENTLUO_MODULE_EXPORT agentluo::IModule* agentluo_create_module() {                                    \
        return new ClassName();                                                                                        \
    }                                                                                                                  \
    extern "C" AGENTLUO_MODULE_EXPORT void agentluo_destroy_module(agentluo::IModule* module) {                        \
        delete module;                                                                                                 \
    }
