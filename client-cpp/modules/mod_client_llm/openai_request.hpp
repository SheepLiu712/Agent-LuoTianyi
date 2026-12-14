#pragma once

#include <agentluo/contracts/client_llm.hpp>
#include <stdexcept>
#include <string>
#include <utility>

namespace agentluo::client_llm_detail {
inline Json user_messages(const Json& payload) {
    Json messages = Json::array();
    auto& message = messages.emplace_back(Json::object());
    message["role"] = "user";
    auto& content = message["content"];
    const auto image = payload.find("image_base64");
    if (image == payload.end() || image->get_ref<const std::string&>().empty()) {
        content = payload.at("prompt");
    } else {
        const auto& data = image->get_ref<const std::string&>();
        content = Json::array();
        auto& text = content.emplace_back(Json::object());
        text["type"] = "text";
        text["text"] = payload.at("prompt");
        auto& part = content.emplace_back(Json::object());
        part["type"] = "image_url";
        part["image_url"]["url"] = data.starts_with("data:") ? data : "data:image/png;base64," + data;
    }
    return messages;
}

inline Json completion_body(const Json& payload, const ClientLlmProviderConfig& config) {
    Json body = payload.value(payload.contains("params") ? "params" : "options", Json::object());
    if (!body.is_object())
        throw std::invalid_argument("LLM options must be an object");
    body["messages"] = payload.contains("messages") ? payload.at("messages") : user_messages(payload);
    if (!body["messages"].is_array())
        throw std::invalid_argument("LLM messages must be an array");
    if (payload.value("use_json", false))
        body["response_format"] = {{"type", "json_object"}};
    if (payload.contains("enable_thinking"))
        body["enable_thinking"] = payload.at("enable_thinking");
    body["model"] = config.model;
    body["stream"] = config.stream;
    if (config.stream)
        body["stream_options"] = {{"include_usage", true}};
    else
        body.erase("stream_options");
    return body;
}

inline ClientModelType model_type(const Json& item) {
    return {item.at("id"),
            item.at("name"),
            item.at("model_kind"),
            item.value("requires_json", false),
            item.value("requires_thinking", false)};
}
} // 命名空间 agentluo::client_llm_detail
