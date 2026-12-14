/**
 * 依赖公共 UI 布局类型、运行路径与互斥锁，声明配置查找和线程安全的布局存储。
 */
#pragma once
#include <agentluo/contracts/ui_layout.hpp>
#include <agentluo/contracts/json.hpp>
#include <string>
#include <agentluo/kernel/module.hpp>
#include <filesystem>
#include <mutex>

namespace agentluo::ui_shell {
// 默认配置只读；用户修改保存在 data_dir/ui_layout.json。
// 依次查找 config_dir、profile 父目录、安装默认配置和构建树配置。
std::filesystem::path ui_config_path(const RuntimePaths& paths, const char* filename);

class LayoutStore {
  public:
    explicit LayoutStore(const RuntimePaths& paths, const std::string& default_preset = {});
    Json snapshot() const;
    UiLayoutConfig layout() const;
    bool dirty() const;
    std::string last_error() const;
    void apply(const Json& patch); // 经校验的事务式合并
    void set_plugin(const std::string& id, const Json& patch);
    void apply_preset(const std::string& name);
    void save(); // 通过 private_file 原子写入；失败时保留 dirty 标记
    void discard();

  private:
    static Json merge_and_validate(const Json& current, const Json& patch);
    mutable std::mutex mutex_;
    Json document_, saved_, defaults_;
    std::filesystem::path save_path_;
    std::string last_error_;
};
} // 命名空间 agentluo::ui_shell
