#pragma once
#include "limits.hpp"
#include <agentluo/contracts/dynamics.hpp>
#include <utility>

namespace agentluo::dynamics_detail {
constexpr std::size_t kMaximumPageLimit = 100;

inline void check_identifier(const Json& item, const char* key) {
    const auto& value = item.at(key).get_ref<const std::string&>();
    check_string(value, kIdentifierBytes);
}

inline void check_item(const Json& item) {
    check_identifier(item, "id");
    if (item.contains("content"))
        check_string(item.at("content").get_ref<const std::string&>(), kContentBytes);
    if (item.contains("dynamic_id"))
        check_identifier(item, "dynamic_id");
}

inline double item_timestamp(const Json& item) {
    return item.contains("timestamp") && item.at("timestamp").is_number() ? item.at("timestamp").get<double>() : 0.0;
}

inline DynamicPost post_item(Json item) {
    check_item(item);
    return {item.at("id").get<std::string>(), item.value("content", std::string{}),
            item_timestamp(item), std::move(item)};
}

inline DynamicComment comment_item(Json item) {
    check_item(item);
    return {item.at("id").get<std::string>(), item.at("dynamic_id").get<std::string>(),
            item.value("content", std::string{}), item_timestamp(item), std::move(item)};
}

inline Json& items_of(Json& page) {
    auto& items = page.at("items");
    if (!items.is_array() || items.size() > kMaximumPageLimit)
        throw std::length_error("dynamics page item limit");
    return items;
}

inline Json checked_page(Json page) {
    for (const auto& item : items_of(page))
        check_item(item);
    return page;
}

} // namespace agentluo::dynamics_detail
