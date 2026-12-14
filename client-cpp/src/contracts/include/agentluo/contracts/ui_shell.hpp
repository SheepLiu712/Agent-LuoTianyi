#pragma once
#include <agentluo/contracts/ui_plugin.hpp>
#include <string>

namespace agentluo {
// 注册/配置可在任意线程调用。提供方、动作、
// 激活及自定义绘制在渲染所有者线程执行，不得
// 阻塞。原生插件在 stop() 中注销，然后再释放资源。
// 原生注册必须位于模块的 ResourceScope 内。工作线程在
// start() 中捕获 current_resource_identity()，并在注册前进入 ResourceScope(identity)，
// 以跨线程传播 DSO 所有权。宿主注册使用
// 显式宿主 ResourceScope；无所有者的原生注册会被拒绝。
// 第三方 DSO 必须与内核使用相同的 C++ ABI 和 Json 版本。
class IUiShellService {
  public:
    static constexpr const char* kServiceId = "agentluo.ui_shell.v1";
    virtual ~IUiShellService() = default;
    virtual void register_plugin(UiPluginDescriptor descriptor) = 0;
    virtual void unregister_plugin(const std::string& plugin_id) = 0;
    virtual bool load_declarative_plugin_file(const std::string& json_path) = 0;
    virtual bool load_declarative_plugin_json(const Json& manifest) = 0;
    virtual void set_plugin_visible(const std::string& plugin_id, bool visible) = 0;
    virtual bool is_plugin_visible(const std::string& plugin_id) const = 0;
    virtual void set_plugin_order(const std::string& plugin_id, int order) = 0;
    virtual void set_plugin_slot(const std::string& plugin_id, UiSlot slot) = 0;
    virtual void apply_layout_config(const Json& layout_json) = 0;
    virtual Json export_layout_config() const = 0;
    virtual void save_layout_config() = 0;
    virtual void apply_layout_preset(const std::string& preset_name) = 0;
    virtual void set_theme(const std::string& theme_id) = 0;
    virtual std::string current_theme() const = 0;
    virtual void open_drawer(const std::string& plugin_id) = 0;
    virtual void close_drawer() = 0;
    virtual std::string active_drawer() const = 0;
    virtual Json list_plugins() const = 0;
};
}
