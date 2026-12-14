#include <agentluo/contracts/device_health.hpp>
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/call.hpp>
#include <agentluo/contracts/chat.hpp>
#include <agentluo/contracts/diagnostics.hpp>
#include <agentluo/contracts/dynamics.hpp>
#include <agentluo/contracts/system.hpp>
#include <agentluo/kernel/kernel_events.hpp>
#include <future>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#include "command_runner.hpp"
#include "capacity.hpp"
#include "log_ring.hpp"
#include <agentluo/support/async_service.hpp>
#include <agentluo/support/module_config.hpp>

namespace agentluo::diagnostics_detail {
class Diagnostics final : public IDiagnosticsService {
    std::shared_ptr<std::atomic<bool>> stopped_ = std::make_shared<std::atomic<bool>>(false);
    ConnectivityProber prober_;
    DiagnosticsCommands commands_;
    RedactedLogRing logs_;
    capacity::Executor executor_;

  public:
    Diagnostics(ModuleContext& context, const Json& config)
        : prober_(stopped_, config.value("ca_file", std::string{})),
          commands_(context, stopped_, prober_, config) {
    }

    void stop() {
        *stopped_ = true;
        executor_.stop();
    }

    std::string redact_sensitive(std::string text) const override {
        return redact_log_sensitive(std::move(text));
    }

    void record_log(std::string level, std::string module, std::string message) override {
        if (*stopped_)
            throw std::runtime_error("diagnostics stopped");
        logs_.record(std::move(level), std::move(module), std::move(message));
    }

    std::future<ConnectivityProbe> probe_connectivity(std::string url, long timeout_ms) override {
        const auto bytes = capacity::string_bytes(url, capacity::kUrlBytes);
        return executor_.submit([this, url = std::move(url), timeout_ms] {
            return prober_.probe(url, timeout_ms);
        }, bytes);
    }

    std::future<void> export_redacted_logs(std::string path) override {
        const auto bytes = capacity::string_bytes(path, capacity::kPathBytes);
        return executor_.submit([this, path = std::move(path)] {
            if (*stopped_)
                throw std::runtime_error("diagnostics stopped");
            logs_.export_to(path);
        }, bytes);
    }

    std::future<CommandResult> execute_command(std::string line) override {
        const auto bytes = capacity::string_bytes(line, kMaxCommandBytes);
        return executor_.submit([this, line = std::move(line)] {
            auto result = commands_.command(line);
            capacity::result_bytes(result);
            return result;
        }, bytes, capacity::kCommandResultBytes);
    }

    std::future<std::vector<CommandResult>> run_script(std::vector<std::string> lines) override {
        const auto bytes = capacity::script_bytes(lines);
        return executor_.submit([this, lines = std::move(lines)] {
            std::vector<CommandResult> results;
            results.reserve(lines.size());
            if (results.capacity() > capacity::kScriptResultBytes / sizeof(CommandResult))
                throw std::length_error("script result vector exceeds 1048576 retained bytes");
            auto retained = capacity::add(sizeof(results), results.capacity() * sizeof(CommandResult),
                                                       capacity::kScriptResultBytes);
            for (const auto& line : lines) {
                auto result = commands_.command(line);
                const auto result_bytes = capacity::result_bytes(result);
                if (result_bytes > capacity::kScriptResultBytes - retained)
                    throw std::length_error("script results exceed 1048576 retained bytes; stopped after " +
                                            std::to_string(results.size() + 1) + " commands");
                retained += result_bytes;
                results.push_back(std::move(result));
            }
            return results;
        }, bytes, capacity::kScriptResultBytes);
    }
};

class DiagnosticsModule final : public IModule {
    std::shared_ptr<Diagnostics> service_;
    EventBus::Subscription alerts_, lifecycle_;

  public:
    ModuleManifest manifest() const override {
        ModuleManifest manifest{"diagnostics"};
        manifest.provides_services.push_back({IDiagnosticsService::kServiceId, 1});
        manifest.service_dependencies = {{IAuthService::kServiceId, 1, false},
                                         {IChatService::kServiceId, 1, false},
                                         {IDynamicsService::kServiceId, 1, false},
                                         {ICallService::kServiceId, 1, false},
                                         {IDeviceHealthService::kServiceId, 1, false},
                                         {IKernelControlService::kServiceId, 1, false}};
        manifest.needs_main_thread_tick = true;
        return manifest;
    }

    void init(ModuleContext& context) override {
        service_ = std::make_shared<Diagnostics>(context, runtime_config(context));
        context.services().register_service<IDiagnosticsService>(service_);
        std::weak_ptr<Diagnostics> weak = service_;
        alerts_ = context.event_bus().subscribe<SystemAlertEvent>([weak](const auto& event) {
            if (auto diagnostics = weak.lock())
                diagnostics->record_log(event.level, event.code, event.message);
        });
        lifecycle_ = context.event_bus().subscribe<ModuleLifecycleEvent>([weak](const auto& event) {
            if (auto diagnostics = weak.lock())
                diagnostics->record_log("info", event.module_id, event.state + " " + event.detail);
        });
    }

    void start() override {
    }

    void stop() override {
        alerts_.reset();
        lifecycle_.reset();
        if (service_)
            service_->stop();
    }

    void shutdown() override {
        service_.reset();
    }
};
} // namespace agentluo::diagnostics_detail
#if AGENTLUO_DYNAMIC_MODULES
AGENTLUO_EXPORT_CONTRACT_MODULE(agentluo::diagnostics_detail::DiagnosticsModule)
#else
extern "C" agentluo::IModule* agentluo_create_diagnostics() {
    return new agentluo::diagnostics_detail::DiagnosticsModule;
}
#endif
