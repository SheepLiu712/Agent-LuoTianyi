#include "ui_controller.hpp"
#include <agentluo/contracts/audio.hpp>
#include <agentluo/contracts/audio_replay.hpp>
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/base.hpp>
#include <agentluo/contracts/call.hpp>
#include <agentluo/contracts/chat.hpp>
#include <agentluo/contracts/client_llm.hpp>
#include <agentluo/contracts/data_transfer.hpp>
#include <agentluo/contracts/device_health.hpp>
#include <agentluo/contracts/display.hpp>
#include <agentluo/contracts/dynamics.hpp>
#include <agentluo/contracts/json.hpp>
#include <agentluo/contracts/live2d.hpp>
#include <agentluo/contracts/local_ux.hpp>
#include <agentluo/contracts/message.hpp>
#include <agentluo/contracts/pairing.hpp>
#include <agentluo/contracts/render_overlay.hpp>
#include <agentluo/contracts/sync.hpp>
#include <agentluo/contracts/system.hpp>
#include <agentluo/kernel/kernel_events.hpp>
#include <agentluo/support/module_config.hpp>
#include <algorithm>
#include <array>
#include <atomic>
#include <cctype>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstring>
#include <deque>
#include <filesystem>
#include <fstream>
#include <set>
namespace agentluo::ui_shell {
using namespace std::chrono_literals;
const std::array<const char*, 7> kOptionalModules{
    "auth", "sync_sqlite", "chat_ws", "dynamics", "audio", "call", "local_ipc"};
void UiShellController::refresh_metadata() {
    if (metadata_request_.valid()) {
        if (metadata_request_.wait_for(0ms) != std::future_status::ready)
            return;
        try {
            auto result = metadata_request_.get();
            metadata_ = result.ok() ? std::move(result.modules) : std::vector<KernelModuleMetadata>{};
        } catch (...) {
            metadata_.clear();
        }
    }
    if (auto control = services_.find<IKernelControlService>()) {
        ResourceScope scope(identity_);
        metadata_request_ = control->list();
    } else {
        metadata_.clear();
    }
}
Json UiShellController::available_services() {
    const bool call_started = std::any_of(metadata_.begin(), metadata_.end(), [](const auto& item) {
        return item.id == "call" && item.state == "started";
    });
    return {{"auth", bool(services_.find<IAuthService>())},
            {"sync_sqlite", bool(services_.find<ISyncService>())},
            {"chat_ws", bool(services_.find<IChatService>())},
            {"dynamics", bool(services_.find<IDynamicsService>())},
            {"audio", bool(services_.find<IAudioService>())},
            {"call", call_started && bool(services_.find<ICallService>())}};
}
Json UiShellController::module_status() const {
    Json modules = Json::array();
    for (const auto& item : metadata_)
        modules.push_back(
            {{"id", item.id}, {"state", item.state}, {"path", item.path}, {"render_host", item.render_host}});
    return modules;
}
Json UiShellController::live_status() {
    Json live = Json::object();
    try {
        if (auto live_service = services_.find<ILive2DService>()) {
            auto value = live_service->status();
            live = {{"backend", value.backend},
                    {"mouth", value.mouth_open},
                    {"frames", value.rendered_frames},
                    {"motion", value.last_motion},
                    {"transparent", value.transparent},
                    {"degraded", value.degraded},
                    {"degraded_reason", value.degraded_reason}};
        }
    } catch (...) {
    }
    return live;
}
Json UiShellController::call_status() {
    Json call = Json::object();
    try {
        if (auto call_service = services_.find<ICallService>()) {
            auto value = call_service->state();
            call = {{"state", value.state},
                    {"id", value.call_id},
                    {"reason", value.reason},
                    {"seq", value.seq},
                    {"muted", value.data.value("muted", false)}};
        }
    } catch (...) {
    }
    return call;
}
Json UiShellController::replay_status() {
    Json replay = Json::object();
    try {
        if (auto replay_service = services_.find<IAudioReplayService>()) {
            const auto value = replay_service->status();
            replay = {{"state", value.state},
                      {"message_uuid", value.message_uuid},
                      {"progress_ms", value.progress_ms},
                      {"duration_ms", value.duration_ms}};
        }
    } catch (...) {
    }
    return replay;
}
void UiShellController::refresh_pairing() {
    Json pairing_summary = Json::object();
    try {
        if (auto pairing_service = services_.find<IPairingService>()) {
            const auto pairing_status = pairing_service->status();
            pairing_summary = {{"url", pairing_status.value("url", std::string{})},
                               {"code", pairing_status.value("code", std::string{})},
                               {"paired", pairing_status.value("paired", false)},
                               {"code_expires_in", pairing_status.value("code_expires_in", std::int64_t{})},
                               {"qr_size", pairing_status.value("qr_size", 0)},
                               {"qr_matrix", pairing_status.value("qr_matrix", Json::array())}};
        }
    } catch (...) {
    }
    update([&](Json& snapshot) {
        snapshot["pairing"] = std::move(pairing_summary);
    });
}
void UiShellController::refresh_health() {
    Json health = Json::object();
    // 健康状态每秒最多轮询一次；提供方可能在读取时采样 procfs。
    if (std::chrono::steady_clock::now() >= next_health_) {
        next_health_ = std::chrono::steady_clock::now() + 1s;
        try {
            if (auto health_service = services_.find<IDeviceHealthService>())
                health = health_service->snapshot_json();
        } catch (...) {
        }
        update([&](Json& snapshot) {
            snapshot["health"] = health;
        });
    } else if (!services_.contains(IDeviceHealthService::kServiceId))
        update([](Json& snapshot) {
            snapshot["health"] = Json::object();
        });
}
Json UiShellController::reloadable_module_status(const Json& modules) {
    std::set<std::string> reloadable(kOptionalModules.begin(), kOptionalModules.end());
    for (const auto& item : metadata_)
        if (item.id != "ui_shell")
            reloadable.insert(item.id);
    Json unloaded = Json::array();
    for (const auto& id : reloadable)
        if (std::none_of(modules.begin(), modules.end(), [&](const auto& item) {
                return item.value("id", "") == id;
            }))
            unloaded.push_back(id);

    return unloaded;
}
void UiShellController::refresh_status() {
    refresh_metadata();
    refresh_pairing();
    const auto available = available_services();
    const auto modules = module_status();
    bool chat_ready = false;
    std::string audio_backend = "unloaded";
    // 这些均为受本地互斥锁保护的快照，绝非网络 future。
    const auto live_snapshot = live_status();
    const auto call_snapshot = call_status();

    try {
        if (auto chat_service = services_.find<IChatService>())
            chat_ready = chat_service->chat_ready();
    } catch (...) {
    }
    try {
        if (auto audio_service = services_.find<IAudioService>())
            audio_backend = audio_service->backend();
    } catch (...) {
    }
    std::string user_id;
    refresh_health();
    const auto replay_snapshot = replay_status();

    try {
        if (auto auth_service = services_.find<IAuthService>())
            if (auto tokens = auth_service->tokens())
                user_id = tokens->user_id;
    } catch (...) {
    }
    std::string sync_provider = "unloaded";
    for (const auto& item : modules)
        if (item["id"] == "sync_sqlite" || item["id"] == "sync_memory")
            sync_provider = item["id"].get<std::string>();
    const auto unloaded = reloadable_module_status(modules);
    bool transparent = live_snapshot.value("transparent", true);
    try {
        if (auto display = services_.find<IDisplayHost>())
            transparent = display->is_transparent();
    } catch (...) {
    }
    update([&](Json& snapshot) {
        const auto& identity = user_id;
        if (snapshot.value("account_identity", std::string{}) != identity) {
            state_->chat_.clear();
            snapshot["history"] = Json::object();
            snapshot["dynamics"] = Json::object();
            snapshot["replay"] = Json::object();
            snapshot["account_identity"] = identity;
        }
        snapshot["services"] = available;
        snapshot["modules"] = modules;
        snapshot["live2d"] = live_snapshot;
        snapshot["call"] = call_snapshot;
        snapshot["chat_ready"] = chat_ready;
        snapshot["audio_backend"] = audio_backend;
        snapshot["replay"] = replay_snapshot;
        snapshot["logged_in"] = !user_id.empty();
        snapshot["user_id"] = user_id.empty() ? "登录" : user_id;
        snapshot["transparent"] = transparent;
        snapshot["sync_provider"] = sync_provider;
        snapshot["reloadable_modules"] = unloaded;
    });
}
void UiShellController::subscribe_state_events(EventBus& events) {
    subscribe<UiPluginActionEvent>(events, [](Json& snapshot, const UiPluginActionEvent& event) {
        if (event.plugin_id.size() > 192 || event.action_id.size() > 192 || !event.payload.is_object())
            return;
        try {
            (void)json_memory_cost(event.payload, kMaxUiDocumentBytes);
            snapshot["last_plugin_action"] = {
                {"plugin_id", event.plugin_id}, {"action_id", event.action_id}, {"payload", event.payload}};
        } catch (const std::length_error&) {
            record_failure(snapshot, "ui.plugin_action", "plugin action exceeds byte budget");
        }
    });
    subscribe<AgentStateEvent>(events, [](Json& snapshot, const auto& event) {
        snapshot["agent_state"] = event.state;
    });
    subscribe<ConnectionStateEvent>(events, [](Json& snapshot, const auto& event) {
        snapshot["connection"][event.channel] = {{"state", event.state}, {"detail", event.detail}};
    });
    subscribe<DynamicsUnreadEvent>(events, [](Json& snapshot, const auto& event) {
        snapshot["unread"] = event.status.has_unread;
        snapshot["unread_count"] = event.status.unread_count;
    });
    const std::weak_ptr<SharedState> messages = state_;
    subscriptions_.push_back(events.subscribe<ChatMessageReceivedEvent>([messages](const auto& event) {
        if (auto snapshot = messages.lock()) {
            std::lock_guard lock(snapshot->mutex_);
            if (snapshot->value_["running"] != true)
                return;
            const auto& item = event.message;
            try {
                if (item.delivery_state == "sending" && !item.client_msg_id.empty() &&
                    !snapshot->sending_uuid_.empty() && snapshot->sending_thread_ == std::this_thread::get_id()) {
                    snapshot->chat_.bind(snapshot->sending_uuid_, snapshot->sending_client_id_, item.client_msg_id);
                    snapshot->sending_client_id_ = item.client_msg_id;
                }
                snapshot->chat_.merge(item);
            } catch (const std::exception& error) {
                record_failure(snapshot->value_, "chat.receive", error.what());
            }
        }
    }));
    subscriptions_.push_back(events.subscribe<CacheResetEvent>([messages](const auto&) {
        if (auto snapshot = messages.lock()) {
            std::lock_guard lock(snapshot->mutex_);
            if (snapshot->value_["running"] != true)
                return;
            snapshot->chat_.clear();
            snapshot->value_["history"] = Json::object();
        }
    }));
    subscribe<SensorEvent>(events, [](Json& snapshot, const auto& event) {
        if (!event.payload.is_object())
            return;
        const auto kind = (event.kind == "illuminance" || event.kind == "ambient_light") ? "light" : event.kind;
        if (kind == "temperature" || kind == "humidity" || kind == "light" || kind == "presence" || kind == "gateway")
            snapshot["sensors"][kind] = event.payload;
    });
    subscribe<ModuleLifecycleEvent>(events, [](Json& snapshot, const auto& event) {
        if (event.module_id == "audio" && (event.state == "stopped" || event.state == "loaded")) {
            snapshot["audio_generation"] = snapshot["audio_generation"].template get<std::uint64_t>() + 1;
            snapshot["recording"] = false;
        }
    });
}
UiShellController::UiShellController(ModuleContext& context)
    : services_(context.services()), dispatcher_(context.owner_dispatcher()), paths_(context.paths()),
      events_(context.event_bus()) {
    const auto config = runtime_config(context);
    default_layout_preset_ = config.value("default_layout_preset", std::string{});
    paths_.config_dir = config.value("config_dir", paths_.config_dir);
    paths_.data_dir = config.value("data_dir", paths_.data_dir);
    server_url_ = config.value("server_url", std::string("http://127.0.0.1:18765"));
    update([&](Json& snapshot) {
        snapshot["server_url"] = server_url_;
        snapshot["sensors"] = Json::object();
    });
    subscribe_state_events(context.event_bus());
}
Json UiShellController::snapshot() const {
    std::lock_guard lock(state_->mutex_);
    Json result = Json::object();
    for (auto field = state_->value_.begin(); field != state_->value_.end(); ++field)
        result[field.key()] = field.value();
    result["messages"] = state_->chat_.snapshot();
    const auto& history = state_->value_.at("history");
    const auto history_bytes =
        history.empty() ? 0 : ui_shell::json_memory_cost(history, ui_shell::ChatWindow::kHistoryBytes);
    result["chat_memory"] = {{"bytes", state_->chat_.bytes() + history_bytes},
                             {"limit", ui_shell::ChatWindow::kMaxBytes},
                             {"count", state_->chat_.size()},
                             {"preview_bytes", ui_shell::ChatWindow::kPreviewBytes}};
    return result;
}
} // namespace agentluo::ui_shell
