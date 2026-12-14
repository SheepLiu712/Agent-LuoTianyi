#pragma once
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <limits>
#include <string>

namespace agentluo {
struct JsonBudget {
    std::size_t max_depth{64};
    std::size_t max_nodes{std::numeric_limits<std::size_t>::max()};
    std::size_t node_bytes{sizeof(Json)};
    bool charge_capacity{true};
};

// Return limit + 1 (saturated) on rejected input. Stop before descending into an over-budget subtree.
inline std::size_t estimate_json_bytes(const Json& value, std::size_t limit, JsonBudget budget = {}) noexcept {
    auto remaining = limit;
    const auto charge = [&](std::size_t bytes) {
        if (bytes > remaining)
            return false;
        remaining -= bytes;
        return true;
    };
    const auto charge_string = [&](const std::string& text) {
        return charge(budget.charge_capacity ? text.capacity() : text.size());
    };
    const auto visit = [&](const auto& self, const Json& node, std::size_t depth) -> bool {
        if (depth > budget.max_depth || !budget.max_nodes || !charge(budget.node_bytes))
            return false;
        --budget.max_nodes;
        if (node.is_string())
            return charge_string(node.get_ref<const std::string&>());
        if (!node.is_structured())
            return !node.is_discarded() && !node.is_binary();
        if (budget.charge_capacity && node.is_array()) {
            const auto& items = node.get_ref<const Json::array_t&>();
            const auto spare = items.capacity() - items.size();
            if (spare > remaining / sizeof(Json))
                return false;
            remaining -= spare * sizeof(Json);
        }
        for (auto it = node.begin(); it != node.end(); ++it) {
            if (node.is_object() && !charge_string(it.key()))
                return false;
            if (!self(self, it.value(), depth + 1))
                return false;
        }
        return true;
    };
    if (visit(visit, value, 0))
        return limit - remaining;
    return limit == std::numeric_limits<std::size_t>::max() ? limit : limit + 1;
}
} // namespace agentluo
