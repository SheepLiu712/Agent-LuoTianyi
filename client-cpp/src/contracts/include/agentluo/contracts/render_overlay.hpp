#pragma once
#include <functional>
#include <string>
#include <utility>

namespace agentluo {
class IRenderOverlayHost {
  public:
    static constexpr const char* kServiceId = "agentluo.render_overlay.v1";
    virtual ~IRenderOverlayHost() = default;
    // 借用句柄：仅在宿主运行期间、于其所有者线程上有效。
    // headless_test 返回空句柄；其回调不得调用 GL。
    virtual void* native_sdl_window() const = 0;
    virtual void* native_gl_context() const = 0;
    virtual std::pair<int, int> drawable_size() const = 0;
    // 回调在所有者线程上按注册顺序运行，执行时不持有宿主锁。
    // 在所有者线程注册/注销。插件在 stop() 中注销；注册时
    // 捕获其 ResourceIdentity。所有者停止后，其剩余回调会被移除。
    virtual void register_overlay(const std::string& id, std::function<void(int, int, double)> draw_cb) = 0;
    virtual void unregister_overlay(const std::string& id) = 0;
    virtual void register_sdl_event_filter(const std::string& id, std::function<bool(const void*)> filter_cb) = 0;
    virtual void unregister_sdl_event_filter(const std::string& id) = 0;
};
}
