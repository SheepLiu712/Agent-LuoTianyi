#pragma once
#include <agentluo/contracts/json.hpp>
#include <agentluo/kernel/module.hpp>

namespace agentluo {
inline void to_json(Json& j, const ServiceDescriptor& value) {
    j = {{"service_id", value.service_id}, {"interface_version", value.interface_version}};
}
inline void from_json(const Json& j, ServiceDescriptor& value) {
    j.at("service_id").get_to(value.service_id);
    value.interface_version = j.value("interface_version", 1);
}
inline void to_json(Json& j, const ServiceDependency& value) {
    j = {{"service_id", value.service_id}, {"min_version", value.min_version}, {"required", value.required}};
}
inline void from_json(const Json& j, ServiceDependency& value) {
    j.at("service_id").get_to(value.service_id);
    value.min_version = j.value("min_version", 1);
    value.required = j.value("required", true);
}
}
