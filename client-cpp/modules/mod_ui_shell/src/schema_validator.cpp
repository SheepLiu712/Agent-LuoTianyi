#include <algorithm>
#include <cmath>
#include <cstring>
#include <functional>
#include <tuple>
#include <ui_shell/imgui_scope.hpp>
#include <ui_shell/memory_budget.hpp>
#include <ui_shell/schema_renderer.hpp>

namespace agentluo::ui_shell {
using namespace detail;
namespace {
void validate_slider(const Json& value) {
    for (const auto* key : {"min", "max"})
        if (!value.contains(key) || !value[key].is_number() || !std::isfinite(value[key].get<double>()))
            throw std::invalid_argument("slider bounds and value must be finite numbers");
    if (value.contains("value") && (!value["value"].is_number() || !std::isfinite(value["value"].get<double>())))
        throw std::invalid_argument("slider value must be finite");
    if (value["min"].get<double>() >= value["max"].get<double>())
        throw std::invalid_argument("invalid slider range");
}
} // 匿名命名空间
bool UiSchemaRenderer::validate(const Json& schema, std::string* error_message) {
    try {
        (void)json_memory_cost(schema, kMaxUiDocumentBytes);
        const std::set<std::string> types{
            "tags",        "section",       "row_header", "composer", "feed_card", "metrics_grid", "switch_grid",
            "switch_list", "progress_card", "kv_form",    "text",     "card",      "grid",         "metric_bar",
            "switch",      "button",        "input",      "list",     "badge",     "tabs",         "slider"};
        std::size_t count = 0;
        std::function<void(const Json&, unsigned)> visit = [&](const Json& value, unsigned depth) {
            if (depth > 32 || ++count > 4096)
                throw std::invalid_argument("schema exceeds structural limit");
            if (value.is_array()) {
                for (const auto& child : value)
                    visit(child, depth + 1);
                return;
            }
            if (!value.is_object())
                throw std::invalid_argument("schema node must be an object");
            if (value.contains("type") &&
                (!value["type"].is_string() || !types.contains(value["type"].get<std::string>())))
                throw std::invalid_argument("unsupported schema block type");
            for (const auto* key : {"blocks", "items", "fields", "actions", "tabs"})
                if (value.contains(key)) {
                    if (!value[key].is_array())
                        throw std::invalid_argument(std::string(key) + " must be an array");
                    visit(value[key], depth + 1);
                }
            if (value.contains("on") && !value["on"].is_boolean())
                throw std::invalid_argument("switch on must be boolean");
            if (value.contains("secret") && !value["secret"].is_boolean())
                throw std::invalid_argument("secret must be boolean");
            if (value.contains("primary") && !value["primary"].is_boolean())
                throw std::invalid_argument("primary must be boolean");
            if (value.contains("payload") && !value["payload"].is_object())
                throw std::invalid_argument("action payload must be an object");
            for (const auto* key : {"id", "action"})
                if (value.contains(key) &&
                    (!value[key].is_string() || value[key].get_ref<const std::string&>().size() > 192))
                    throw std::invalid_argument("schema ID or action exceeds byte budget");
            if (value.contains("percent") &&
                (!value["percent"].is_number() || !std::isfinite(value["percent"].get<double>())))
                throw std::invalid_argument("percent must be finite");
            if (value.contains("columns") && (!value["columns"].is_number_integer() ||
                                              value["columns"].get<int>() < 1 || value["columns"].get<int>() > 12))
                throw std::invalid_argument("grid columns must be 1..12");
            if (value.value("type", std::string{}) == "slider") {
                validate_slider(value);
            }
        };
        if (!schema.is_object() && !schema.is_array())
            throw std::invalid_argument("schema must be object or array");
        visit(schema, 0);
        return true;
    } catch (const std::exception& error) {
        if (error_message)
            *error_message = error.what();
        return false;
    }
}
} // namespace agentluo::ui_shell
