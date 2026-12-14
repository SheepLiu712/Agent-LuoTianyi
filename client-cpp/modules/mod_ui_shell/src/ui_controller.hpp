#pragma once
#include "../builtin_plugins/builtin_plugins.hpp"
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/display.hpp>
#include <agentluo/contracts/kernel_control.hpp>
#include <agentluo/contracts/render_overlay.hpp>
#include <agentluo/contracts/ui_action.hpp>
#include <agentluo/kernel/logger.hpp>
#include <agentluo/kernel/module.hpp>
#include <atomic>
#include <condition_variable>
#include <deque>
#include <thread>
#include <ui_shell/action_bridge.hpp>
#include <ui_shell/chat_window.hpp>
#include <ui_shell/memory_budget.hpp>
#include <ui_shell/shell_core.hpp>
namespace agentluo::ui_shell {
class Completion;
struct GraphicsState;
struct SharedState {
    mutable std::mutex mutex_;
    // 仅动作工作线程上的同步出站事件可绑定提供方生成的 ID。
    std::thread::id sending_thread_;
    std::string sending_uuid_, sending_client_id_;
    ui_shell::ChatWindow chat_;
    Json value_ = {{"running", true},
                   {"headless", true},
                   {"overlay_frames", 0},
                   {"filter_events", 0},
                   {"completed", 0},
                   {"failed", 0},
                   {"pending", 0},
                   {"busy", false},
                   {"agent_state", "unknown"},
                   {"connection", Json::object()},
                   {"history", Json::object()},
                   {"dynamics", Json::object()},
                   {"comments", Json::object()},
                   {"unread", false},
                   {"unread_count", 0},
                   {"agreement_required", false},
                   {"audio_generation", 0},
                   {"agreement", Json::object()},
                   {"services", Json::object()},
                   {"modules", Json::array()},
                   {"panels", {{"auth", true}, {"chat", true}, {"call", true}, {"dynamics", true}, {"console", true}}}};
};
class UiShellController final : public IUiActionService, public std::enable_shared_from_this<UiShellController> {
    ServiceRegistry& services_;
    std::shared_ptr<OwnerDispatcher> dispatcher_;
    std::future<KernelControlResult> metadata_request_;
    std::vector<KernelModuleMetadata> metadata_;
    ResourceIdentity identity_ = current_resource_identity();
    const std::thread::id owner_ = std::this_thread::get_id();
    std::shared_ptr<SharedState> state_ = std::make_shared<SharedState>();
    std::shared_ptr<IRenderOverlayHost> host_;   // 唯一的硬服务依赖
    std::shared_ptr<IDisplayHost> display_host_; // 用于 z_order < live2d 的可选背景宿主
    std::vector<EventBus::Subscription> subscriptions_;
    std::shared_ptr<GraphicsState> graphics_;
    bool overlay_registered_{}, filter_registered_{}, backdrop_registered_{};
    std::atomic<bool> stopping_{false};
    // 管理器析构可能在非所有者线程调用 stop。必须等最后一次
    // 绘制/过滤结束后，才能释放 ImGui/后端状态。
    std::mutex graphics_mutex_;
    std::mutex queue_mutex_;
    std::condition_variable wake_;
    struct Job {
        std::string action_;
        Json payload_;
        std::shared_ptr<Completion> promise_;
        std::shared_ptr<void> budget_ticket_;
        bool bridge_{};
    };
    std::deque<Job> queue_;
    std::vector<std::weak_ptr<Completion>> posted_;
    ui_shell::UiActionBudget action_budget_;
    std::shared_ptr<ui_shell::UiActionBridge> bridge_actions_;
    std::thread worker_;
    // 仅工作线程使用的协议门控状态；绝不通过快照或日志导出。
    std::string gated_action_;
    std::string gated_server_;
    Json gated_args_;
    AgreementDocument agreement_;
    std::uintptr_t recording_id_{};
    std::uint64_t recording_generation_{}; // 动作结束后不保留任何提供方强/弱引用句柄
    RuntimePaths paths_;
    EventBus& events_;
    std::shared_ptr<ui_shell::UiShellCore> shell_;
    std::vector<std::string> builtin_ids_;
    std::string server_url_;
    std::chrono::steady_clock::time_point next_health_{};
    template <class Callback> void update(Callback&& callback) {
        std::lock_guard lock(state_->mutex_);
        callback(state_->value_);
    }
    void owner_only() const {
        if (std::this_thread::get_id() != owner_)
            throw std::logic_error("UI shell graphics require the owner thread");
    }
    template <class T> std::shared_ptr<T> require() {
        auto service = services_.find<T>();
        if (!service)
            throw std::runtime_error(std::string("module not loaded: ") + T::kServiceId);
        return service;
    }
    template <class T> T await(std::future<T> future) {
        for (;;) {
            if (stopping_)
                throw std::runtime_error("UI shell stopped");
            const auto status = future.wait_for(std::chrono::milliseconds{10});
            if (status == std::future_status::ready || status == std::future_status::deferred)
                return future.get();
        }
    }
    template <class T> T await(std::shared_future<T> future) {
        for (;;) {
            if (stopping_)
                throw std::runtime_error("UI shell stopped");
            const auto status = future.wait_for(std::chrono::milliseconds{10});
            if (status == std::future_status::ready)
                return future.get();
            if (status == std::future_status::deferred)
                throw std::runtime_error("deferred shared service future is unsupported");
        }
    }
    template <class Event, class Callback> void subscribe(EventBus& bus, Callback callback) {
        const std::weak_ptr<SharedState> weak = state_;
        subscriptions_.push_back(bus.subscribe<Event>([weak, callback](const Event& event) {
            if (auto snapshot = weak.lock()) {
                std::lock_guard lock(snapshot->mutex_);
                if (snapshot->value_["running"] == true)
                    callback(snapshot->value_, event);
            }
        }));
    }
    std::string default_layout_preset_;
    void connect_host();
    void disconnect_host();
    void stop_jobs();
    void execute_owner_action(const Job& job);
    Json accept_agreement(const std::shared_ptr<IAuthService>& auth);
    Json request_auth(const std::shared_ptr<IAuthService>& auth, const std::string& action, Json& payload);
    Json auth_action(const std::string& action, Json payload);
    Json pairing_action(const std::string& action, const Json& payload);
    void prepare_local_message(ChatMessageItem& local, const std::string& retry, const std::string& text);
    void unbind_local_message(ChatMessageItem& local);
    void complete_local_message(const ChatMessageItem& local, const std::string& status, const std::string& error);
    template <class Callback>
    Json send_chat(const std::string& type, const std::string& text, const std::string& retry, Callback callback);
    Json send_image(const Json& payload);
    Json chat_send_action(const std::string& action, const Json& payload);
    Json ui_action(const std::string& action, const Json& payload);
    Json cache_action(const std::string& action, const Json& payload);
    Json data_action(const std::string& action, const Json& payload);
    Json call_action(const std::string& action, const Json& payload);
    Json dynamics_action(const std::string& action, const Json& payload);
    Json history_action(const Json& payload);
    Json replay_action(const std::string& action);
    Json quick_prompts_action();
    Json play_message_action(const std::string& action, const Json& payload);
    Json configure_client_llm(const Json& payload);
    Json record_audio_action();
    Json settings_action(const std::string& action, const Json& payload);
    Json execute(const std::string& action, const Json& payload);
    static void execute_owner_job(const std::weak_ptr<UiShellController>& weak, const Job& job);
    void submit_control(const std::shared_ptr<Job>& job);
    void finish(const Job& job, Json result);
    static void record_failure(Json& snapshot, const std::string& action, const std::string& error);
    void fail(const Job& job, const std::string& error);
    void collect_bridge_results();
    void run();
    std::shared_ptr<ui_shell::builtin::UiAppBridge> make_bridge();
    std::future<Json> submit_action(std::string action, Json payload, bool bridge);
    void refresh_metadata();
    Json available_services();
    Json module_status() const;
    Json live_status();
    Json call_status();
    Json replay_status();
    void refresh_pairing();
    void refresh_health();
    Json reloadable_module_status(const Json& modules);
    void refresh_status();
    void subscribe_state_events(EventBus& events);

    void init_imgui();
    void shutdown_graphics();
    bool filter(const void* event);
    void draw_backdrop(int width, int height, double);
    void draw(int width, int height, double delta_seconds);

  public:
    void start();
    void stop();
    std::shared_ptr<IUiShellService> shell() const;
    Json snapshot() const override;
    std::future<Json> submit(std::string action, Json payload) override;
    explicit UiShellController(ModuleContext& context);
};
} // namespace agentluo::ui_shell
