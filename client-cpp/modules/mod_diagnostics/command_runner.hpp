#pragma once
#include <agentluo/contracts/device_health.hpp>
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/call.hpp>
#include <agentluo/contracts/chat.hpp>
#include <agentluo/contracts/diagnostics.hpp>
#include <agentluo/contracts/dynamics.hpp>
#include <agentluo/contracts/json.hpp>
#include <agentluo/kernel/module.hpp>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <future>
#include <memory>
#include <vector>
#include <stdexcept>
#include <string>
#include <utility>
#include "command_parser.hpp"
#include "capacity.hpp"
#include "connectivity.hpp"
#include <agentluo/contracts/kernel_control.hpp>
#include <agentluo/kernel/resource_scope.hpp>

namespace agentluo::diagnostics_detail {
using namespace std::chrono_literals;
class DiagnosticsCommands {
    static constexpr std::size_t kMaxModuleDependencies = 1024;
    ServiceRegistry& services_;
    ResourceIdentity identity_ = current_resource_identity();
    std::shared_ptr<std::atomic<bool>> stopped_;
    ConnectivityProber& prober_;
    long timeout_ms_;
    std::chrono::milliseconds command_timeout_;
    using Clock = std::chrono::steady_clock;
    struct CommandTimeout {};

    template <class T> T await(std::future<T> future, Clock::time_point deadline) {
        for (;;) {
            if (*stopped_)
                throw std::runtime_error("diagnostics stopped");
            const auto now = Clock::now();
            if (now >= deadline)
                throw CommandTimeout{};
            const auto state = future.wait_until(std::min(now + 10ms, deadline));
            if (state == std::future_status::ready)
                return future.get();
            if (state == std::future_status::deferred)
                throw std::runtime_error("deferred service future unsupported");
        }
    }

    template <class T> std::shared_ptr<T> require(const char* module) {
        auto service = services_.find<T>();
        if (!service)
            throw std::runtime_error(std::string("module unavailable: ") + module);
        return service;
    }

    CommandResult module_list(const std::vector<KernelModuleMetadata>& modules) {
        Json list = Json::array();
        constexpr auto limit = capacity::kCommandResultBytes;
        std::size_t retained = sizeof(Json) + sizeof(Json::array_t);
        for (const auto& module : modules) {
            // Check source strings before copying, then charge the actual JSON row once.
            auto projected = retained;
            const auto check = [&](const std::string& value) {
                projected = capacity::add(projected, capacity::string_bytes(value, limit, limit), limit);
            };
            check(module.id);
            check(module.state);
            check(module.path);
            for (const auto* dependencies : {&module.requires_mods, &module.optional_mods}) {
                if (dependencies->size() > kMaxModuleDependencies)
                    throw std::length_error("module dependency result exceeds 1024 entries");
                projected = capacity::add(projected, dependencies->size() * sizeof(Json), limit);
                for (const auto& dependency : *dependencies)
                    check(dependency);
            }
            Json row = {{"id", module.id}, {"state", module.state}, {"path", module.path},
                        {"requires", module.requires_mods}, {"optional", module.optional_mods}};
            retained = capacity::add(retained, capacity::json_bytes(row), limit);
            const auto previous = list.get_ref<const Json::array_t&>().capacity();
            list.push_back(std::move(row));
            const auto growth = list.get_ref<const Json::array_t&>().capacity() - previous;
            retained = capacity::add(retained, growth * sizeof(Json), limit);
        }
        return capacity::from_json(true, std::move(list));
    }

    CommandResult control_command(const std::string& command, const std::string& argument,
                                  Clock::time_point deadline) {
        auto control = services_.find<IKernelControlService>();
        if (!control)
            return {false, "module unavailable: kernel control"};
        try {
            // Restore the module's creation identity, never the command caller's principal.
            // The provider owns the queue lease; abandoning a future needs no owner tick.
            ResourceScope scope(identity_);
            KernelControlOptions options;
            if (command_timeout_ > 0ms)
                options.timeout = std::min(command_timeout_, options.timeout);
            KernelControlResult result;
            if (command == "/modules") {
                result = await(control->list(options), deadline);
            } else if (command == "/load") {
                KernelModuleRequest request;
                request.id = argument;
                request.options = options;
                result = await(control->load(std::move(request)), deadline);
            } else {
                result = await(control->unload(argument, options), deadline);
            }
            if (*stopped_)
                return {false, "diagnostics stopped"};
            if (!result.ok())
                return {false, redact_log_sensitive(capacity::error_text(result.detail.c_str()))};
            if (command == "/modules")
                return module_list(result.modules);
            return {true, argument, {{"id", argument}}};
        } catch (const CommandTimeout&) {
            throw;
        } catch (const std::length_error&) {
            throw;
        } catch (...) {
            // A provider exception is not a safe kernel detail, even after pattern redaction.
            return {false, *stopped_ ? "diagnostics stopped" : "module operation failed"};
        }
    }

    CommandResult probe_command(std::string argument) {
        if (argument.empty()) {
            auto auth = require<IAuthService>("auth (or supply /probe URL)");
            argument = auth->server_url();
        }
        if (argument.size() > capacity::kUrlBytes)
            return {false, "probe URL exceeds 8192 bytes"};
        auto probe_result = prober_.probe(argument, timeout_ms_);
        Json data = {{"category", probe_result.category},
                     {"http_status", probe_result.http_status},
                     {"latency_ms", probe_result.latency_ms},
                     {"detail", probe_result.detail}};
        return capacity::from_json(probe_result.category == "OK", std::move(data));
    }

    CommandResult service_command(const std::string& command_name, const std::string& argument,
                                  Clock::time_point deadline) {
        if (command_name == "/say") {
            if (argument.empty())
                throw std::invalid_argument("usage: /say <text>");
            auto chat = require<IChatService>("chat_ws");
            auto data = await(chat->send_text(argument), deadline);
            return capacity::from_json(true, std::move(data));
        }
        if (command_name == "/dynamics") {
            auto dynamics = require<IDynamicsService>("dynamics");
            auto data = await(dynamics->list_dynamics(), deadline);
            return capacity::from_json(true, std::move(data));
        }
        if (command_name == "/post") {
            if (argument.empty())
                throw std::invalid_argument("usage: /post <text>");
            auto dynamics = require<IDynamicsService>("dynamics");
            auto post = await(dynamics->create_dynamic(argument), deadline);
            // Reject before making JSON copies of a service's untrusted result strings.
            capacity::string_bytes(post.id, capacity::kCommandResultBytes, capacity::kCommandResultBytes);
            capacity::string_bytes(post.content, capacity::kCommandResultBytes, capacity::kCommandResultBytes);
            Json data = {{"id", std::move(post.id)}, {"content", std::move(post.content)},
                         {"timestamp", post.timestamp}};
            return capacity::from_json(true, std::move(data));
        }
        if (command_name == "/call") {
            auto call = require<ICallService>("call");
            call->start_call(argument.empty() ? "luotianyi" : argument);
            return {true, "call queued"};
        }
        if (command_name == "/hangup") {
            auto call = require<ICallService>("call");
            call->hangup();
            return {true, "hangup queued"};
        }
        return {false, "unknown command; use /help"};
    }

  public:
    DiagnosticsCommands(ModuleContext& context, std::shared_ptr<std::atomic<bool>> stopped, ConnectivityProber& prober,
                        const Json& config)
        : services_(context.services()), stopped_(std::move(stopped)),
          prober_(prober),
          timeout_ms_(std::clamp(config.value("timeout_ms", 3000L), 1L, kMaxProbeTimeoutMs)),
          command_timeout_(std::clamp(config.value("command_timeout_ms", 0L), 0L, kMaxProbeTimeoutMs)) {
    }

    CommandResult command(std::string line) {
        try {
            if (*stopped_)
                throw std::runtime_error("diagnostics stopped");
            const auto deadline = command_timeout_ > 0ms ? Clock::now() + command_timeout_ : Clock::time_point::max();
            auto parsed = parse_command(std::move(line));
            const auto& command_name = parsed.name_;
            auto& argument = parsed.argument_;
            if (command_name == "/help")
                return {true,
                        "/help /health /probe <url> /modules /load <id> /unload <id> /say <text> /dynamics /post "
                        "<text> /call [character_id] /hangup"};
            if (command_name == "/modules" || command_name == "/load" || command_name == "/unload")
                return control_command(command_name, argument, deadline);
            if (command_name == "/health") {
                auto health = require<IDeviceHealthService>("device_health");
                auto data = health->snapshot_json();
                return capacity::from_json(true, std::move(data));
            }
            if (command_name == "/probe")
                return probe_command(argument);
            return service_command(command_name, argument, deadline);
        } catch (const CommandTimeout&) {
            return {false, "diagnostics command deadline exceeded"};
        } catch (const std::length_error&) {
            return {false, "diagnostics command result exceeds 262144 retained bytes"};
        } catch (const std::exception& error) {
            return {false, redact_log_sensitive(capacity::error_text(error.what()))};
        } catch (...) {
            return {false, "command failed"};
        }
    }
};
} // namespace agentluo::diagnostics_detail
