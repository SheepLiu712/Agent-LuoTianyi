#pragma once
#include <agentluo/contracts/display_input.hpp>
#include <functional>
#include <string>
#include <utility>

namespace agentluo {
// Top-left drawable pixels, including offsets. Empty bounds reset to the full drawable.
struct StageBoundsEvent {
    static constexpr const char* kEventId = "agentluo.stage_bounds.v1";
    float x{}, y{}, width{}, height{};
    int drawable_width{}, drawable_height{};
    float stage_scale{1.f}, stage_offset_x{}, stage_offset_y{};
    std::string layout_mode;
};

enum class DisplayBackendType {
    Unknown,
    Headless,
    Sdl2,
    DrmGbm
};

struct DisplayCapabilities {
    DisplayBackendType backend{DisplayBackendType::Unknown};
    bool supports_transparency{false}, supports_gles3{false}, headless_test{false};
    std::string backend_name;
};

class IDisplayHost {
  public:
    static constexpr const char* kServiceId = "agentluo.display_host.v1";
    virtual ~IDisplayHost() = default;
    virtual DisplayCapabilities capabilities() const = 0;
    virtual std::pair<int, int> drawable_size() const = 0;
    virtual void set_transparent(bool transparent) = 0;
    virtual bool is_transparent() const = 0;
    // 注册、原生句柄及输入模拟必须在所有者线程执行。
    // 图层按 z 升序运行；输入按优先级降序运行（同优先级保持原顺序）。
    // 回调捕获 ResourceIdentity，执行时不持有宿主锁。
    virtual void
    register_render_layer(const std::string& id, int z_order, std::function<void(int, int, double)> draw_cb) = 0;
    virtual void unregister_render_layer(const std::string& id) = 0;
    virtual void
    register_input_listener(const std::string& id, int priority, std::function<bool(const DisplayInputEvent&)> cb) = 0;
    virtual void unregister_input_listener(const std::string& id) = 0;
    virtual bool simulate_pointer_down(float norm_x, float norm_y) = 0;
    // 可选借用句柄，标签为 "sdl_window" / "gl_context"；不支持的标签返回 null。
    virtual void* native_handle(const std::string& kind) const = 0;
};
}
