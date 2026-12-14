/**
 * 依赖内核 JSON 值类型与 ImGui，声明主题令牌、只读主题目录及系统字体加载。
 */
#pragma once
#include <agentluo/contracts/json.hpp>
#include <string>
#include <filesystem>
#include <imgui.h>
#include <map>

namespace agentluo::ui_shell {
struct UiTheme {
    std::string id;
    Json tokens;
    ImVec4 color(const char* name) const;
    ImVec4 backdrop(const char* name) const;
    float metric(const char* name) const;
    void apply() const; // 在 ImGui 所有者线程及目标上下文内调用。
};

// 构造后不可变；可在配置线程安全读取。
class ThemeCatalog {
  public:
    explicit ThemeCatalog(const std::filesystem::path& path = {});
    bool contains(const std::string& id) const;
    const UiTheme& get(const std::string& id) const;
    // 在后端构建字体图集前调用一次，绝不在 render_frame 期间调用。
    // 不清除已有字体。候选字体加载失败后回退到默认字体。
    bool load_system_font(const UiTheme& theme) const;

  private:
    std::map<std::string, UiTheme> themes_;
    Json font_candidates_;
};
} // 命名空间 agentluo::ui_shell
