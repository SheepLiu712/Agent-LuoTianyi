#include "module_lifecycle.hpp"
#include "library_retirement.hpp"
#include <agentluo/kernel/kernel_events.hpp>
#include <agentluo/kernel/logger.hpp>
#include <stdexcept>

namespace agentluo::detail {
namespace {
void advance(detail::LifecyclePolicy& policy, detail::LifecycleState next) {
    if (!policy.advance(next))
        throw std::logic_error("invalid module lifecycle transition");
}
void cleanup_error(const std::string& id, const char* message) noexcept {
    try {
        log(LogLevel::Error, id, message);
    } catch (...) {
    }
}
}
void ModuleLifecycle::lifecycle(const LoadedModule& e, const char* state) noexcept {
    try {
        events.publish(ModuleLifecycleEvent{e.manifest.id, state, {}});
    } catch (...) {
    }
}
void ModuleLifecycle::activate(LoadedModule& e) {
    ResourceScope scope(e.identity);
    advance(e.lifecycle, detail::LifecycleState::Initializing);
    e.module->init(*e.context);
    advance(e.lifecycle, detail::LifecycleState::Initialized);
    lifecycle(e, "initialized");
    advance(e.lifecycle, detail::LifecycleState::Starting);
    e.module->start();
    advance(e.lifecycle, detail::LifecycleState::Started);
    lifecycle(e, "started");
}
void ModuleLifecycle::dispose(std::unique_ptr<LoadedModule> e) noexcept {
    if (!e)
        return;
    {
        e->alive->store(false);
        ResourceScope scope(std::move(e->identity));
        if (e->module) {
            if (e->lifecycle.needs_stop()) {
                e->lifecycle.advance(detail::LifecycleState::Stopping);
                try {
                    e->module->stop();
                } catch (...) {
                    cleanup_error(e->manifest.id, "stop threw");
                }
                e->lifecycle.advance(detail::LifecycleState::Stopped);
                lifecycle(*e, "stopped");
            }
            if (e->lifecycle.needs_shutdown()) {
                try {
                    events.remove_owner(e->manifest.id);
                } catch (...) {
                    cleanup_error(e->manifest.id, "event cleanup threw");
                }
                e->lifecycle.advance(detail::LifecycleState::ShuttingDown);
                try {
                    e->module->shutdown();
                } catch (...) {
                    cleanup_error(e->manifest.id, "shutdown threw");
                }
                e->lifecycle.advance(detail::LifecycleState::Shutdown);
                lifecycle(*e, "shutdown");
                try {
                    services.remove_owner(e->manifest.id);
                } catch (...) {
                    cleanup_error(e->manifest.id, "service cleanup threw");
                }
            }
            try {
                e->destroy(e->module);
            } catch (...) {
                cleanup_error(e->manifest.id, "destroy threw");
            }
            e->module = nullptr;
            lifecycle(*e, "destroyed");
        }
    }
    e->lifecycle.advance(detail::LifecycleState::Retired);
    lifecycle(*e, "unloaded");
    e.reset();
    collect_libraries();
}
void ModuleLifecycle::clear(ModuleGraph& graph) noexcept {
    while (!graph.order.empty()) {
        auto node = graph.loaded.extract(graph.order.back());
        graph.order.pop_back();
        dispose(std::move(node.mapped()));
    }
    graph.aliases.clear();
}
}
