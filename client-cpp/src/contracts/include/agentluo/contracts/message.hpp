#pragma once
#include <agentluo/contracts/media.hpp>
#include <cstdint>
#include <string>
#include <vector>

namespace agentluo {
struct ChatMessageItem {
    std::string uuid, role, type, text, history_epoch, client_msg_id;
    std::int64_t chat_index{};
    double timestamp{};
    std::vector<MediaRef> media_refs;
    Json data = Json::object();
    // 仅当前会话使用的投递元数据；绝不属于持久化消息契约。
    std::string delivery_state;
};
}
