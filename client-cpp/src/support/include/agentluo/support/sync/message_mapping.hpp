/**
 * 依赖共享服务数据类型，将服务端历史 JSON 转换为稳定的聊天消息契约。
 */
#pragma once
#include <agentluo/contracts/json.hpp>
#include <agentluo/contracts/media.hpp>
#include <agentluo/contracts/message.hpp>
#include <agentluo/support/sync/message_time.hpp>
#include <cstdint>
#include <string>
#include <utility>
namespace agentluo::sync_contract {
inline std::string optional_string(const Json& body, const char* key, std::string fallback = {}) {
    auto it = body.find(key);
    if (it == body.end() || it->is_null())
        return fallback;
    if (!it->is_string())
        throw std::invalid_argument(std::string("invalid message field: ") + key);
    return it->get<std::string>();
}
inline ChatMessageItem message(const Json& body, const std::string& epoch) {
    ChatMessageItem item;
    item.uuid = body.at("uuid");
    item.chat_index = body.at("index");
    item.history_epoch = epoch;
    item.role = optional_string(body, "source", optional_string(body, "role"));
    item.type = optional_string(body, "type", "text");
    item.text = optional_string(body, "content", optional_string(body, "text"));
    item.client_msg_id = optional_string(body, "client_request_id");
    if (body.contains("timestamp"))
        item.timestamp = message_time(body.at("timestamp"));
    for (const auto& media : body.value("media", Json::array())) {
        MediaRef ref;
        ref.purpose = media.value("purpose", "");
        ref.mime_type = optional_string(media, "mime_type");
        ref.sha256 = optional_string(media, "sha256");
        if (media.contains("byte_length") && !media.at("byte_length").is_null()) {
            if (!media.at("byte_length").is_number_integer() || media.at("byte_length").get<std::int64_t>() < 0)
                throw std::invalid_argument("invalid media byte length");
            ref.size_bytes = media.at("byte_length").get<std::int64_t>();
        }
        ref.metadata = media;
        item.media_refs.push_back(std::move(ref));
    }
    item.data = body;
    return item;
}
}
