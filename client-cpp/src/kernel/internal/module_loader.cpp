#include "module_loader.hpp"
#include "library_retirement.hpp"
#include <cstring>
#include <exception>
#include <stdexcept>
#if AGENTLUO_DYNAMIC_MODULES
#include <dlfcn.h>
#endif

namespace agentluo::detail {
std::unique_ptr<LoadedModule> ModuleLoader::prepare(const ModuleSpec& spec) {
    const auto& id = spec.id;
    const auto& path = spec.path;
    auto entry = std::make_unique<LoadedModule>();
    entry->manifest.id = id;
    entry->identity = {id, {}, entry->alive};
    std::exception_ptr failure;
    try {
        if (id.empty())
            throw std::runtime_error("empty module id");
        ResourceScope neutral({});
        if (path.empty() && factories.contains(id)) {
            auto& factory = factories.at(id);
            entry->destroy = factory.second;
            ResourceScope scope(entry->identity);
            entry->module = factory.first();
        } else {
#if AGENTLUO_DYNAMIC_MODULES
            const auto file = path.empty() ? std::filesystem::path(paths.module_dir) / ("libmod_" + id + ".so") : std::filesystem::path(path);
            entry->path = file.string();
            void* handle = dlopen(entry->path.c_str(), RTLD_NOW | RTLD_LOCAL);
            if (!handle)
                throw std::runtime_error("dlopen " + entry->path + ": " + dlerror());
            entry->identity.library = std::shared_ptr<void>(handle, [](void* h) {
                dlclose(h);
            });
            retain_library(entry->identity.library);
            auto symbol = [&](const char* name) {
                dlerror();
                auto p = dlsym(handle, name);
                const char* err = dlerror();
                if (err)
                    throw std::runtime_error(std::string(name) + ": " + err);
                return p;
            };
            auto version = reinterpret_cast<int (*)()>(symbol("agentluo_module_api_version"));
            const int actual_version = version();
            if (actual_version != kModuleAbiVersion)
                throw std::runtime_error("unsupported module API version: " + id + "; expected=" +
                                         std::to_string(kModuleAbiVersion) + "; actual=" + std::to_string(actual_version));
            auto fingerprint = reinterpret_cast<const char* (*)()>(symbol("agentluo_module_abi_fingerprint"));
            const char* actual = fingerprint();
            if (!actual || std::strcmp(actual, agentluo_expected_abi_fingerprint()) != 0)
                throw std::runtime_error("module ABI fingerprint mismatch: " + id);
            if (validator)
                validator(symbol);
            auto create = reinterpret_cast<IModule* (*)()>(symbol("agentluo_create_module"));
            auto destroy = reinterpret_cast<void (*)(IModule*)>(symbol("agentluo_destroy_module"));
            entry->destroy = destroy;
            ResourceScope scope(entry->identity);
            entry->module = create();
#else
            throw std::runtime_error("no static factory registered: " + id);
#endif
        }
        if (!entry->module)
            throw std::runtime_error("factory returned null: " + id);
        ResourceScope scope(entry->identity);
        entry->manifest = entry->module->manifest();
        if (entry->manifest.id != id || entry->manifest.api_version != kModuleAbiVersion)
            throw std::runtime_error("module manifest ID/API mismatch: " + id);
        entry->context = std::make_unique<ModuleContext>(lifecycle.events, lifecycle.services, spec.config,
                                                         queue.dispatcher(entry->identity), paths);
        lifecycle.lifecycle(*entry, "loaded");
        return entry;
    } catch (const std::exception& e) {
        // 异常对象的析构器和 what() 可能位于 DSO，先在库仍驻留时复制错误。
        try {
            const char* message = e.what();
            throw std::runtime_error(message ? message : "module exception without a message");
        } catch (...) {
            failure = std::current_exception();
        }
    } catch (...) {
        try {
            throw std::runtime_error("non-standard exception while preparing module: " + id);
        } catch (...) {
            failure = std::current_exception();
        }
    }
    // 离开原始异常处理器后，其模块内异常对象已经销毁，才允许 dispose/dlclose。
    lifecycle.dispose(std::move(entry));
    std::rethrow_exception(failure);
}
}
