/**
 * 依赖资源身份与标准容器，声明具备提供者 DSO 所有权的线程安全服务注册表。
 */
#pragma once
#include <utility>
#include <agentluo/kernel/resource_scope.hpp>
#include <memory>
#include <mutex>
#include <stdexcept>
#include <string>
#include <unordered_map>
namespace agentluo {
template <class T> struct ServiceTraits {
    static const char* id() {
        return T::kServiceId;
    }
};
class ServiceRegistry {
    struct Entry {
        std::shared_ptr<void> library;
        std::shared_ptr<void> service;
        std::string owner;
    };

  public:
    template <class T> void register_service(std::shared_ptr<T> service) {
        if (!service)
            throw std::invalid_argument("cannot register null service");
        auto identity = current_resource_identity();
        auto held = make_entry(identity.library, std::move(service), identity.owner);
        std::lock_guard lock(mutex_);
        const std::string id = ServiceTraits<T>::id();
        if (entries_.contains(id))
            throw std::runtime_error("service already registered: " + id);
        entries_.emplace(id, std::move(held));
    }
    template <class T> std::shared_ptr<T> find() const {
        std::lock_guard lock(mutex_);
        auto it = entries_.find(ServiceTraits<T>::id());
        if (it == entries_.end())
            return {};
        return std::shared_ptr<T>(it->second, static_cast<T*>(it->second->service.get()));
    }
    template <class T> bool unregister_service() {
        return erase(ServiceTraits<T>::id(), current_resource_identity().owner);
    }
    // 供仅知道服务 ID 的声明式消费者探测服务是否存在。
    // 不保留提供方，也不暴露无类型指针。
    bool contains(const std::string& id) const {
        std::lock_guard lock(mutex_);
        return entries_.contains(id);
    }
    void remove_owner(const std::string& owner);

  private:
    // 控制块的弱引用析构代码必须属于共享内核，不能留在可卸载的提供方 DSO。
    static std::shared_ptr<Entry>
    make_entry(std::shared_ptr<void> library, std::shared_ptr<void> service, std::string owner);
    bool erase(const std::string& id, const std::string& owner);
    mutable std::mutex mutex_;
    std::unordered_map<std::string, std::shared_ptr<Entry>> entries_;
};
}
