#pragma once
#include <agentluo/kernel/module.hpp>
#include <filesystem>
#include <functional>
#include <memory>
#include <optional>
#include <span>

namespace agentluo {
enum class ModuleError {
    None,
    WrongThread,
    ReentrantMutation,
    EventCallbackMutation,
    QueueFull,
    InvalidArgument,
    NotLoaded,
    DependencyRequired,
    LoadFailed
};
struct ModuleResult {
    ModuleError code{ModuleError::None};
    std::string detail;
    bool ok() const noexcept { return code == ModuleError::None; }
    explicit operator bool() const noexcept { return ok(); }
};
struct ModuleInfo {
    ModuleManifest manifest;
    std::string state;
    std::string path;
    std::vector<std::string> degraded_dependencies;
    std::string status_detail;
};
class ModuleManager {
  public:
    using Factory = std::function<IModule*()>;
    using Destroy = std::function<void(IModule*)>;
    using SymbolLookup = std::function<void*(const char*)>;
    // Invoked after the kernel ABI check and before create. Throw to reject a DSO.
    using AbiValidator = std::function<void(const SymbolLookup&)>;
    ModuleManager(EventBus&, ServiceRegistry&, std::filesystem::path module_dir = "modules",
                  AbiValidator validator = {});
    void set_abi_validator(AbiValidator validator);
    ~ModuleManager();
    ModuleManager(const ModuleManager&) = delete;
    ModuleManager& operator=(const ModuleManager&) = delete;
    void register_factory(
        std::string id, Factory factory, Destroy destroy = [](IModule* p) {
            delete p;
        });
    void set_runtime_paths(RuntimePaths paths);
    const RuntimePaths& runtime_paths() const;
    ModuleResult load_modules(std::span<const ModuleSpec> specs);
    std::optional<ModuleSpec> module_configuration(const std::string& id) const;
    ModuleResult load_module(ModuleSpec spec);
    ModuleResult unload_module(const std::string& id);
    ModuleResult reload_module(const std::string& id, std::optional<ModuleConfig> config = std::nullopt);
    ModuleResult swap_service_provider(const std::string& old_id, ModuleSpec replacement);
    // Owner-only. Returns the replacement closure in activation order, including the target.
    std::vector<std::string> preview_impact(const std::string& id) const;
    void unload_all();
    std::vector<ModuleInfo> list_modules() const;
    // Owner-only snapshot. Checks all retained objects/string bytes before any metadata copy.
    // Throws length_error on count/byte overflow; the existing unbounded ABI remains available.
    std::vector<ModuleInfo> list_modules(std::size_t max_count, std::size_t max_bytes) const;
    void tick_all(double dt_sec);
    bool has_tick_modules() const;
    // 线程安全提交；任务在下次 tick 前于所有者线程运行。
    // unload_all 丢弃当前批次尚未开始的任务；已开始任务正常完成。
    void set_owner_wake_callback(std::function<void()> wake);
    void post(std::function<void()> task);
    std::shared_ptr<OwnerDispatcher> owner_dispatcher() const;
    // Thread-safe shared snapshot: concurrent calls can overwrite the code.
    // It is not a per-call/per-thread result. Text is owner-only; other threads throw.
    ModuleError last_error_code() const;
    const std::string& last_error() const;

  private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};
}
