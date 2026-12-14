/**
 * 依赖公共 UI 值类型与模块内主题，声明图形线程专用的 Schema 校验及输入状态渲染器。
 */
#pragma once
#include <agentluo/contracts/ui_plugin.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <string>
#include <vector>
#include <map>
#include <set>
#include <thread>
#include <ui_shell/theme.hpp>

namespace agentluo::ui_shell {
class UiSchemaRenderer {
  public:
    UiSchemaRenderer() : owner_(std::this_thread::get_id()) {
    }
    // Schema 可以是包含 blocks[] 的对象、块数组或单个带类型的块。
    static bool validate(const Json& schema, std::string* error = nullptr);
    void render(const std::string& scope, const Json& schema, const UiTheme& theme, const UiActionHandler& action);
    void retain_scopes(const std::set<std::string>& scopes);
    std::size_t input_state_count(const std::string& scope) const;
    std::size_t input_state_bytes(const std::string& scope) const;
    static constexpr std::size_t kScopeStateBytes = 256 * 1024;
    static constexpr std::size_t kTotalStateBytes = 1024 * 1024;

  private:
    struct Input {
        std::vector<char> buffer_;
        Json source_;
        bool toggle_{};
        bool editing_{};
        double last_seen_{};
        std::size_t charged_bytes_{};
    };
    struct Pending {
        std::string action_;
        Json payload_;
    };
    struct BlockContext;
    void draw_progress(BlockContext& context);
    void draw_badges(BlockContext& context);
    void draw_row_header(BlockContext& context);
    void draw_form(BlockContext& context);
    void draw_slider(BlockContext& context);
    void draw_input(BlockContext& context);
    void draw_feed_card(BlockContext& context);
    void draw_grid(BlockContext& context);
    void draw_switches(BlockContext& context);
    void draw_metric(BlockContext& context);
    void draw_tabs(BlockContext& context);
    void draw_container(BlockContext& context);
    void draw_toggle(BlockContext& context, const Json& item, const std::string& key);
    const std::thread::id owner_;
    bool budget_limited_{};
    std::map<std::string, std::map<std::string, Input>> inputs_;
    Input* input(const std::string& scope, const std::string& path, const Json& value);
    void blocks(const std::string& scope,
                const std::string& path,
                const Json& nodes,
                const UiTheme& theme,
                std::vector<Pending>& pending,
                unsigned depth);
    void block(const std::string& scope,
               const std::string& path,
               const Json& node,
               const UiTheme& theme,
               std::vector<Pending>& pending,
               unsigned depth);
};
} // 命名空间 agentluo::ui_shell
