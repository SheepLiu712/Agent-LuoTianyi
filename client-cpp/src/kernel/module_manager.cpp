#include <agentluo/kernel/module_manager.hpp>
#include <agentluo/kernel/logger.hpp>
#include "internal/event_callback_guard.hpp"
#include "internal/library_retirement.hpp"
#include "internal/module_snapshot.hpp"
#include "internal/module_transaction.hpp"
#include <algorithm>
#include <cmath>
#include <stdexcept>
#include <thread>

namespace agentluo {
namespace {
const char* rejection_text(ModuleError code) {
    switch (code) {
    case ModuleError::WrongThread:
        return "module lifecycle operations require the manager's owner thread";
    case ModuleError::ReentrantMutation:
        return "reentrant module lifecycle operation rejected; enqueue it on the host thread";
    case ModuleError::EventCallbackMutation:
        return "module lifecycle operation inside an event callback rejected; enqueue it on the host thread";
    default:
        return "module lifecycle operation rejected";
    }
}
struct Mutation {
    bool& flag;
    explicit Mutation(bool& f) : flag(f) {
        flag = true;
    }
    ~Mutation() {
        flag = false;
    }
};
}
struct ModuleManager::Impl {
    const std::thread::id owner = std::this_thread::get_id();
    std::atomic<ModuleError> code{ModuleError::None};
    std::string error;
    bool mutating{};
    std::shared_ptr<detail::OwnerQueue> queue = std::make_shared<detail::OwnerQueue>();
    detail::ModuleGraph graph;
    detail::ModuleLifecycle lifecycle;
    detail::ModuleLoader loader;
    detail::ModuleTransaction transaction{graph, loader, {}};

    Impl(EventBus& events, ServiceRegistry& services, const std::filesystem::path& dir, AbiValidator validator)
        : lifecycle{events, services}, loader{lifecycle, *queue, {}, std::move(validator), {}} {
        loader.paths.module_dir = dir.string();
    }
    void require_owner_thread() {
        if (std::this_thread::get_id() != owner) {
            code = ModuleError::WrongThread;
            throw std::logic_error(rejection_text(ModuleError::WrongThread));
        }
    }
    ModuleResult record(ModuleResult result) {
        code = result.code;
        error = result.detail;
        return result;
    }
    ModuleResult check_mutation() {
        const bool on_owner = std::this_thread::get_id() == owner;
        const auto rejection = detail::LifecyclePolicy::mutation_rejection(
            on_owner, on_owner && mutating, on_owner && detail::event_callback_active());
        if (!on_owner) {
            code = rejection;
            return {rejection, rejection_text(rejection)};
        }
        if (rejection != ModuleError::None)
            return record({rejection, rejection_text(rejection)});
        return record({});
    }
    void require_mutation() {
        if (auto result = check_mutation(); !result)
            throw std::logic_error(result.detail);
    }
    template<class Operation> ModuleResult mutate(Operation operation) {
        if (auto result = check_mutation(); !result)
            return result;
        Mutation guard(mutating);
        return record(operation());
    }
    void clear() noexcept {
        lifecycle.clear(graph);
        queue->cancel();
        detail::collect_libraries();
    }
};
ModuleManager::ModuleManager(EventBus& events, ServiceRegistry& services, std::filesystem::path dir,
                             AbiValidator validator)
    : impl_(std::make_unique<Impl>(events, services, dir, std::move(validator))) {}
ModuleManager::~ModuleManager() {
    impl_->queue->cancel(true);
    if (std::this_thread::get_id() != impl_->owner)
        log(LogLevel::Error, "module_manager", "destroyed on a non-owner thread; forcing cleanup");
    impl_->mutating = true;
    impl_->clear();
}
void ModuleManager::set_runtime_paths(RuntimePaths paths) {
    impl_->require_mutation();
    if (!impl_->graph.loaded.empty()) {
        impl_->code = ModuleError::InvalidArgument;
        throw std::logic_error("set runtime paths before loading modules");
    }
    if (paths.module_dir.empty())
        paths.module_dir = impl_->loader.paths.module_dir;
    impl_->loader.paths = std::move(paths);
}
const RuntimePaths& ModuleManager::runtime_paths() const {
    impl_->require_owner_thread();
    return impl_->loader.paths;
}
void ModuleManager::set_abi_validator(AbiValidator validator) {
    impl_->require_mutation();
    if (!impl_->graph.loaded.empty()) {
        impl_->code = ModuleError::InvalidArgument;
        throw std::logic_error("set ABI validator before loading modules");
    }
    impl_->loader.validator = std::move(validator);
}
ModuleError ModuleManager::last_error_code() const {
    return impl_->code.load();
}
const std::string& ModuleManager::last_error() const {
    impl_->require_owner_thread();
    return impl_->error;
}
void ModuleManager::register_factory(std::string id, Factory factory, Destroy destroy) {
    impl_->require_mutation();
    if (id.empty() || !factory || !destroy ||
        !impl_->loader.factories.try_emplace(std::move(id), std::move(factory), std::move(destroy)).second) {
        impl_->code = ModuleError::InvalidArgument;
        throw std::invalid_argument("invalid or duplicate module factory");
    }
}
ModuleResult ModuleManager::load_modules(std::span<const ModuleSpec> specs) {
    return impl_->mutate([&] { return impl_->transaction.load(specs); });
}
ModuleResult ModuleManager::load_module(ModuleSpec spec) {
    return impl_->mutate([&] {
        impl_->transaction.apply_defaults(spec);
        return impl_->transaction.load({&spec, 1});
    });
}
std::optional<ModuleSpec> ModuleManager::module_configuration(const std::string& id) const {
    impl_->require_owner_thread();
    return impl_->transaction.configuration(id);
}
ModuleResult ModuleManager::unload_module(const std::string& id) {
    return impl_->mutate([&] { return impl_->transaction.unload(id); });
}
ModuleResult ModuleManager::reload_module(const std::string& id, std::optional<ModuleConfig> config) {
    return impl_->mutate([&] {
        return impl_->transaction.replace_module(id, {id, {}, std::move(config).value_or(ModuleConfig{})});
    });
}
ModuleResult ModuleManager::swap_service_provider(const std::string& old_id, ModuleSpec replacement) {
    return impl_->mutate([&] { return impl_->transaction.replace_module(old_id, std::move(replacement)); });
}
std::vector<std::string> ModuleManager::preview_impact(const std::string& id) const {
    impl_->require_owner_thread();
    return impl_->graph.impact(id);
}
void ModuleManager::unload_all() {
    if (!impl_->check_mutation())
        return;
    Mutation guard(impl_->mutating);
    impl_->clear();
}
std::vector<ModuleInfo> ModuleManager::list_modules() const {
    impl_->require_owner_thread();
    return detail::snapshot(impl_->graph);
}
std::vector<ModuleInfo> ModuleManager::list_modules(std::size_t max_count, std::size_t max_bytes) const {
    impl_->require_owner_thread();
    return detail::snapshot(impl_->graph, max_count, max_bytes);
}
bool ModuleManager::has_tick_modules() const {
    impl_->require_owner_thread();
    return impl_->queue->pending() || std::ranges::any_of(impl_->graph.loaded, [](const auto& entry) {
        return entry.second->manifest.needs_main_thread_tick;
    });
}
void ModuleManager::set_owner_wake_callback(std::function<void()> wake) {
    impl_->require_owner_thread();
    impl_->queue->set_wake(std::move(wake));
}
void ModuleManager::post(std::function<void()> task) {
    const auto code = owner_dispatcher()->post(std::move(task));
    if (code == OwnerDispatchCode::EmptyTask) {
        impl_->code = ModuleError::InvalidArgument;
        throw std::invalid_argument("empty owner task");
    }
    if (code == OwnerDispatchCode::QueueFull) {
        impl_->code = ModuleError::QueueFull;
        throw std::length_error("module control queue full");
    }
    if (code == OwnerDispatchCode::Closed)
        throw std::logic_error("owner dispatcher closed");
}
std::shared_ptr<OwnerDispatcher> ModuleManager::owner_dispatcher() const {
    return impl_->queue->dispatcher(current_resource_identity());
}
void ModuleManager::tick_all(double dt) {
    impl_->require_mutation();
    if (!std::isfinite(dt) || dt < 0) {
        impl_->code = ModuleError::InvalidArgument;
        throw std::invalid_argument("invalid tick delta");
    }
    impl_->queue->drain();
    Mutation guard(impl_->mutating);
    for (const auto& id : impl_->graph.order) {
        auto& entry = *impl_->graph.loaded.at(id);
        if (entry.manifest.needs_main_thread_tick) {
            ResourceScope scope(entry.identity);
            entry.module->tick(dt);
        }
    }
    detail::collect_libraries();
}
}
