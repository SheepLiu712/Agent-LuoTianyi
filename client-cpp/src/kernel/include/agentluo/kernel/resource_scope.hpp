/**
 * 依赖共享指针与字符串，声明跨线程传播的模块资源身份和线程局部 DSO 作用域。
 */
#pragma once
#include <atomic>
#include <memory>
#include <string>

namespace agentluo {
// 定义在共享内核中，绝不能是各 DSO 头文件内各自独立的单例。
struct ResourceIdentity {
    std::string owner;
    std::shared_ptr<void> library;
    std::shared_ptr<const std::atomic<bool>> instance_alive{};

    bool active() const noexcept {
        return !instance_alive || instance_alive->load();
    }
};
ResourceIdentity current_resource_identity();
class ResourceScope {
  public:
    explicit ResourceScope(ResourceIdentity identity);
    ~ResourceScope();
    ResourceScope(const ResourceScope&) = delete;
    ResourceScope& operator=(const ResourceScope&) = delete;

  private:
    ResourceIdentity previous_;
};
}
