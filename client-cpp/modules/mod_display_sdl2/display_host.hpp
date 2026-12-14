#pragma once
#include "idle_backlight_controller.hpp"
#include "sdl_backend.hpp"
#include <agentluo/contracts/display.hpp>
#include <agentluo/contracts/render_overlay.hpp>
#include <agentluo/kernel/module.hpp>
#include <algorithm>
#include <mutex>
#include <thread>

namespace agentluo::display {
class DisplayHost final : public IDisplayHost, public IRenderOverlayHost, public IDisplayInputRouter {
    EventBus& events_;
    ResourceIdentity identity_ = current_resource_identity();
    const std::thread::id owner_ = std::this_thread::get_id();
    mutable std::mutex mutex_;
    bool stopped_{false}, headless_{}, transparent_{true};
    int width_, height_;
    SdlWindowBackend backend_;
    IdleBacklightController idle_;
    std::optional<DisplayIdlePolicy::Mode> reported_mode_;
    template <class Fn> struct Callback {
        ResourceIdentity identity_;
        std::string id_;
        Fn function_;
        int order_{};
        bool active_{true};
    };
    using Draw = Callback<std::function<void(int, int, double)>>;
    using Filter = Callback<std::function<bool(const void*)>>;
    using Input = Callback<std::function<bool(const DisplayInputEvent&)>>;
    std::vector<std::shared_ptr<Draw>> layers_, overlays_;
    std::vector<std::shared_ptr<Filter>> filters_;
    std::vector<std::shared_ptr<Input>> inputs_;
    void owner_only() const;
    void running() const;
    void alert(const std::string& code, const std::string& message);
    void report_state(bool force = false);
    std::string note_input(bool force = false);
    template <class T> static void erase_callback(std::vector<std::shared_ptr<T>>& list, const std::string& id) {
        for (auto& callback : list)
            if (callback->id_ == id)
                callback->active_ = false;
        std::erase_if(list, [&](const auto& callback) {
            return callback->id_ == id;
        });
    }
    template <class T, class Fn> static bool dispatch(const std::vector<std::shared_ptr<T>>& list, Fn invoke) {
        const auto snapshot = list;
        for (const auto& callback : snapshot)
            if (callback->active_) {
                ResourceScope scope(callback->identity_);
                if (invoke(callback->function_))
                    return true;
            }
        return false;
    }
    bool filter(const SDL_Event& event);
    bool input(const DisplayInputEvent& event);

  public:
    DisplayHost(ModuleContext& context,
                const agentluo::Json& config,
                DisplayIdlePolicy::Now now = DisplayIdlePolicy::Clock::now);
    ~DisplayHost() override;
    // 此入口也用于纯 CPU 测试，过滤器始终先接收原始 SDL 事件。
    void process_event(const SDL_Event& event);
    bool dispatch_input(const DisplayInputEvent& event) override;
    void poll_input();
    bool set_brightness(int value);
    // SensorEvent 控制命令契约保持服务虚表不变：
    // display.control 支持查询状态和设置设备原始单位的背光值。
    // 结果为 display.control.result，display.state 的 last_input_ms 使用单调时钟。
    void control(const Json& payload);
    void release() noexcept;
    DisplayCapabilities capabilities() const override;
    std::pair<int, int> drawable_size() const override;
    void set_transparent(bool value) override;
    bool is_transparent() const override;
    void* native_handle(const std::string& kind) const override {
        owner_only();
        if (kind == "sdl_window")
            return backend_.window();
        if (kind == "gl_context")
            return backend_.context();
        return nullptr;
    }
    void* native_sdl_window() const override {
        return native_handle("sdl_window");
    }
    void* native_gl_context() const override {
        return native_handle("gl_context");
    }
    void register_render_layer(const std::string& id,
                               int z_order,
                               std::function<void(int, int, double)> invoke_callback) override;
    void unregister_render_layer(const std::string& id) override;
    void register_input_listener(const std::string& id,
                                 int priority,
                                 std::function<bool(const DisplayInputEvent&)> invoke_callback) override;
    void unregister_input_listener(const std::string& id) override;
    void register_overlay(const std::string& id, std::function<void(int, int, double)> invoke_callback) override;
    void unregister_overlay(const std::string& id) override;
    void register_sdl_event_filter(const std::string& id, std::function<bool(const void*)> invoke_callback) override;
    void unregister_sdl_event_filter(const std::string& id) override;
    bool simulate_pointer_down(float x, float y) override;
    void remove_owner(const std::string& owner);
    void tick(double delta_seconds);
};
} // namespace agentluo::display
