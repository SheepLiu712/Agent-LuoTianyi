#include "library_retirement.hpp"
#include <mutex>
#include <vector>

namespace agentluo::detail {
namespace {
// dlclose 仅在所有 DSO 删除器返回后，由内核栈帧执行。
struct Retired {
    std::mutex mutex;
    std::vector<std::shared_ptr<void>> handles;
};
Retired& retired() {
    static auto* value = new Retired;
    return *value;
}
}
void retain_library(const std::shared_ptr<void>& handle) {
    auto& store = retired();
    std::lock_guard lock(store.mutex);
    store.handles.push_back(handle);
}
void collect_libraries() noexcept try {
    std::vector<std::shared_ptr<void>> closing;
    {
        auto& r = retired();
        std::lock_guard lock(r.mutex);
        for (auto it = r.handles.begin(); it != r.handles.end();) {
            if (it->use_count() == 1) {
                closing.push_back(std::move(*it));
                it = r.handles.erase(it);
            } else
                ++it;
        }
    }
} catch (...) {
    // Allocation failure leaves uncollected handles in the retired store for a later pass.
}
}
