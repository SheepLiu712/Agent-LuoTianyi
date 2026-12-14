#pragma once
#include <agentluo/contracts/ui_action.hpp>
#include <agentluo/contracts/live2d.hpp>
#include <agentluo/contracts/call.hpp>
#include <agentluo/contracts/chat.hpp>
#include <agentluo/contracts/dynamics.hpp>
#include <agentluo/contracts/system.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <string>
#include <utility>
#include "rpc.hpp"
#include <agentluo/contracts/kernel_control.hpp>
#include <agentluo/kernel/module.hpp>
#include <atomic>
#include <chrono>
#include <future>
#include <memory>
#include <optional>

namespace agentluo::local_ipc_detail {
class RpcDispatcher {
    ModuleContext& context_;
    std::shared_ptr<std::atomic<bool>> alive_;

    template <class T> std::shared_ptr<T> service() {
        auto value = context_.services().find<T>();
        if (!value)
            throw RpcError("MODULE_NOT_LOADED", std::string("service not loaded: ") + T::kServiceId);
        return value;
    }

    static Json module_list(const KernelControlResult& result) {
        constexpr std::size_t kMaxModuleRows = 128;
        Json rows = Json::array();
        std::size_t retained_bytes = 128;
        for (const auto& info : result.modules) {
            if (rows.size() >= kMaxModuleRows)
                throw RpcError("RESPONSE_TOO_LARGE", "IPC module list item limit exceeded");
            Json provides = Json::array();
            for (const auto& provided : info.provides)
                provides.push_back({{"service_id", provided.service_id},
                                    {"interface_version", provided.interface_version}});
            Json row = {{"id", info.id},
                        {"state", info.state},
                        {"path", info.path},
                        {"requires", info.requires_mods},
                        {"optional", info.optional_mods},
                        {"provides", std::move(provides)},
                        {"degraded_dependencies", info.degraded},
                        {"status_detail", info.status_detail}};
            const auto row_bytes = rpc_json_bytes(row, kMaxRpcResultBytes);
            if (row_bytes > kMaxRpcResultBytes - retained_bytes)
                throw RpcError("RESPONSE_TOO_LARGE", "IPC module list byte limit exceeded");
            retained_bytes += row_bytes;
            rows.push_back(std::move(row));
        }
        return {{"modules", std::move(rows)}};
    }

    static void control_error(const KernelControlResult& result, const std::string& method,
                              const std::string& id, const std::string& old_id) {
        using Code = KernelControlCode;
        if (result.code == Code::Denied) {
            if (method == "module.unload" && id == "local_ipc")
                throw RpcError("SELF_UNLOAD_FORBIDDEN", "local_ipc cannot unload itself");
            if (method == "module.reload" && id == "local_ipc")
                throw RpcError("SELF_RELOAD_FORBIDDEN", "local_ipc cannot reload itself");
            if (method == "module.swap" && (id == "local_ipc" || old_id == "local_ipc"))
                throw RpcError("SELF_SWAP_FORBIDDEN", "local_ipc cannot swap itself");
        }
        if (result.code == Code::Expired)
            throw RpcError("REQUEST_TIMEOUT", "IPC owner request expired before execution");
        if (result.code == Code::Cancelled || result.code == Code::Stopped)
            throw RpcError("IPC_STOPPED", "local IPC stopped before the request executed");
        if (result.code == Code::InvalidRequest)
            throw RpcError("INVALID_PARAMS", "invalid request parameters");
        if (result.code == Code::QueueFull)
            throw RpcError("REQUEST_FAILED", "IPC request failed");
        if (result.code == Code::LimitExceeded) {
            if (method == "module.list")
                throw RpcError("RESPONSE_TOO_LARGE", "IPC module list limit exceeded");
            throw RpcError("CAPACITY_EXCEEDED", "IPC pending byte or structure limit");
        }
        // Kernel-authored details contain neither configuration nor manager exception text.
        throw RpcError("MODULE_OPERATION_FAILED", result.detail);
    }

    AwaitResult control_request(const std::string& method, const Json& params, std::shared_ptr<PendingLease> lease) {
        KernelModuleRequest request;
        request.options.request_alive = alive_;
        request.options.timeout = std::chrono::duration_cast<std::chrono::milliseconds>(kRpcResultLifetime);
        std::string old_id;
        if (method != "module.list") {
            request.id = params.at(method == "module.swap" ? "new_id" : "id").get<std::string>();
            if (method == "module.swap")
                old_id = params.at("old_id").get<std::string>();
            if ((method == "module.load" || method == "module.swap") && params.contains("path"))
                request.path = params.at("path").get<std::string>();
            if (method != "module.unload" && params.contains("config")) {
                if (!params.at("config").is_object())
                    throw RpcError("INVALID_PARAMS", "invalid request parameters");
                request.config = params.at("config");
            }
        }
        const auto control = context_.services().find<IKernelControlService>();
        if (!control)
            throw RpcError("MODULE_OPERATION_FAILED", "kernel control unavailable");
        if (!*alive_)
            throw RpcError("IPC_STOPPED", "local IPC stopped before the request executed");
        std::future<KernelControlResult> future;
        const auto id = request.id;
        if (method == "module.list")
            future = control->list(request.options);
        else if (method == "module.load")
            future = control->load(std::move(request));
        else if (method == "module.unload")
            future = control->unload(request.id, request.options);
        else if (method == "module.reload")
            future = control->reload(std::move(request));
        else
            future = control->swap_provider(old_id, std::move(request));
        auto pending = await(std::move(future), control,
                             [method, id, old_id](KernelControlResult result) -> Json {
                                 if (!result.ok())
                                     control_error(result, method, id, old_id);
                                 if (method == "module.list")
                                     return module_list(result);
                                 if (method == "module.swap")
                                     return {{"old_id", old_id}, {"new_id", id}};
                                 return {{"id", id}};
                             }, std::move(lease));
        return [alive = alive_, pending = std::move(pending)]() -> std::optional<Json> {
            if (!*alive)
                throw RpcError("IPC_STOPPED", "local IPC stopped before the request executed");
            return pending();
        };
    }

    AwaitResult dispatch_service(const std::string& method, const Json& params) {
        if (method == "chat.send_text") {
            auto service_handle = service<IChatService>();
            return await(
                service_handle->send_text(params.at("text").get<std::string>()), service_handle, [](Json value) {
                    return value;
                });
        }
        if (method == "chat.send_touch") {
            auto service_handle = service<IChatService>();
            service_handle->send_touch(params.at("touch_area").get<std::string>());
        } else if (method == "call.start") {
            auto service_handle = service<ICallService>();
            service_handle->start_call(params.at("character_id").get<std::string>());
        } else if (method == "call.hangup") {
            auto service_handle = service<ICallService>();
            service_handle->hangup(params.value("reason", std::string("user_hangup")));
        } else if (method == "dynamics.create") {
            auto service_handle = service<IDynamicsService>();
            return await(service_handle->create_dynamic(params.at("content").get<std::string>()),
                         service_handle,
                         [](DynamicPost value) {
                             if (value.content.size() > kMaxRpcResultBytes ||
                                 rpc_json_bytes(value.data, kMaxRpcResultBytes) > kMaxRpcResultBytes)
                                 throw RpcError("RESPONSE_TOO_LARGE", "IPC dynamic result limit exceeded");
                             Json result = Json::object();
                             result["id"] = std::move(value.id);
                             result["content"] = std::move(value.content);
                             result["timestamp"] = value.timestamp;
                             result["data"] = std::move(value.data);
                             return result;
                         });
        } else if (method == "live2d.set_expression")
            context_.event_bus().publish(ExpressionEvent{params.at("expression").get<std::string>(), {}});
        else if (method == "sensor.event")
            context_.event_bus().publish(SensorEvent{params.at("kind").get<std::string>(), params.at("payload")});
        else
            throw RpcError("METHOD_NOT_FOUND", "unknown method: " + method);
        return immediate(Json::object());
    }

  public:
    RpcDispatcher(ModuleContext& context, std::shared_ptr<std::atomic<bool>> alive)
        : context_(context), alive_(std::move(alive)) {
    }

    AwaitResult dispatch(const Json& request, std::shared_ptr<PendingLease> lease = {}) {
        if (!request.is_object() || !request.contains("id") || !request.contains("method") ||
            !request["method"].is_string())
            throw RpcError("INVALID_REQUEST", "id and string method are required");
        if (!valid_rpc_id(request.at("id")))
            throw RpcError("INVALID_REQUEST", "id must be a scalar or a string of at most 128 bytes");
        const auto method = request.at("method").get<std::string>();
        const auto params = request.value("params", Json::object());
        if (!params.is_object())
            throw RpcError("INVALID_PARAMS", "params must be an object");
        if (method.starts_with("ui.")) {
            auto service_handle = service<IUiActionService>();
            return await(service_handle->submit(method, params), service_handle, [](Json value) {
                return value;
            });
        }
        if (method == "module.list" || method == "module.load" || method == "module.unload" ||
            method == "module.reload" || method == "module.swap")
            return control_request(method, params, std::move(lease));
        return dispatch_service(method, params);
    }
};
} // namespace agentluo::local_ipc_detail
