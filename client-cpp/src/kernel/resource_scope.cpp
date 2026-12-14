/**
 * 依赖内核资源身份与标准库移动语义，维护线程局部的 DSO 资源作用域。
 */
#include <agentluo/kernel/resource_scope.hpp>
#include <utility>
namespace agentluo {
namespace {
thread_local ResourceIdentity identity;
}
ResourceIdentity current_resource_identity() {
    return identity;
}
ResourceScope::ResourceScope(ResourceIdentity next) : previous_(std::move(identity)) {
    identity = std::move(next);
}
ResourceScope::~ResourceScope() {
    identity = std::move(previous_);
}
}
