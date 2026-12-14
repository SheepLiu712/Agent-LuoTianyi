/**
 * 依赖内核服务与公共 UI 契约，声明模块内部微内核、图形初始化及舞台边界查询。
 */
#pragma once
#include <agentluo/contracts/ui_shell.hpp>
#include <agentluo/contracts/ui_layout.hpp>
#include <agentluo/contracts/ui_plugin.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <string>
#include <agentluo/kernel/module.hpp>
#include <memory>

namespace agentluo::ui_shell {
struct UiStageBounds {
    float x{}, y{}, width{}, height{}, scale{1}, offset_x{}, offset_y{};
};
class UiShellCore final : public IUiShellService {
  public:
    // 在渲染所有者线程上，于 shell 模块的 ResourceScope 内构造
    // （静态嵌入时使用显式的宿主 ResourceScope）。
    UiShellCore(ServiceRegistry& services, EventBus& events, RuntimePaths paths, const std::string& preset = {});
    ~UiShellCore() override;
    UiShellCore(const UiShellCore&) = delete;
    UiShellCore& operator=(const UiShellCore&) = delete;
    void register_plugin(UiPluginDescriptor descriptor) override;
    void unregister_plugin(const std::string& plugin_id) override;
    bool load_declarative_plugin_file(const std::string& json_path) override;
    bool load_declarative_plugin_json(const Json& manifest) override;
    void set_plugin_visible(const std::string& plugin_id, bool visible) override;
    bool is_plugin_visible(const std::string& plugin_id) const override;
    void set_plugin_order(const std::string& plugin_id, int order) override;
    void set_plugin_slot(const std::string& plugin_id, UiSlot slot) override;
    void apply_layout_config(const Json& layout_json) override;
    Json export_layout_config() const override;
    void save_layout_config() override;
    void apply_layout_preset(const std::string& preset_name) override;
    void set_theme(const std::string& theme_id) override;
    std::string current_theme() const override;
    void open_drawer(const std::string& plugin_id) override;
    void close_drawer() override;
    std::string active_drawer() const override;
    Json list_plugins() const override;

    // 第 2 批适配器在 CreateContext 之后、后端上传字体之前调用。
    void initialize_graphics();
    // 仅在构造线程上，于 ImGui::NewFrame 与 ImGui::Render 之间调用。
    // 无窗口调用若没有当前上下文，则不执行任何 ImGui 操作。
    void begin_layout(int width, int height, double dt);
    void dispatch_plugin_action(const std::string& plugin_id, const std::string& action, const Json& payload);
    void render_frame(int width, int height, double dt);
    std::size_t scan_declarative_plugins();
    UiStageBounds stage_bounds() const; // 供舞台适配器使用的视口与模型变换
    UiStageBounds compute_stage_bounds(int width, int height) const;
    Json current_theme_tokens() const;
    bool layout_dirty() const;
    void shutdown(); // 在模块 stop 返回前解除订阅并等待插件静默
  private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};
} // 命名空间 agentluo::ui_shell
