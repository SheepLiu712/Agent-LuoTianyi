#pragma once
#include <agentluo/kernel/resource_scope.hpp>
#include <exception>
#include <future>
#include <utility>

namespace agentluo {
template <class T>
std::future<T> make_failed_future(std::exception_ptr error, ResourceIdentity identity) {
    // Keep the provider DSO pinned by the shared state until the exception is consumed or discarded.
    std::packaged_task<T()> failed([identity = std::move(identity), error = std::move(error)]() -> T {
        ResourceScope scope(identity);
        std::rethrow_exception(error);
    });
    auto future = failed.get_future();
    failed();
    return future;
}

template <class Operation>
auto service_request(Operation&& operation, ResourceIdentity identity) -> decltype(operation()) {
    try {
        return operation();
    } catch (...) {
        using Value = decltype(operation().get());
        return make_failed_future<Value>(std::current_exception(), std::move(identity));
    }
}
} // namespace agentluo
