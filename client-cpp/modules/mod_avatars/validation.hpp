#pragma once
#include "limits.hpp"
#include <agentluo/support/auth/session.hpp>
#include <agentluo/support/json_budget.hpp>
#include <stdexcept>
#include <string>

namespace agentluo::avatars_detail {
inline void check_string(const std::string& value, std::size_t limit) {
    if (value.size() > limit || value.capacity() > limit)
        throw http::CapacityError("avatar string allocation limit exceeded");
}

inline void check_header(const std::string& value, std::size_t limit) {
    check_string(value, limit);
    for (unsigned char character : value)
        if (character < 32 || character == 127)
            throw std::runtime_error("invalid avatar header value");
}

// 公共估算已计入数组空闲容量。头像还要计入已用槽位，并限制每个键和值的保留容量。
inline void json_bytes(const Json& value, std::size_t limit = kMaximumAvatarResponseBytes) {
    auto bytes = estimate_json_bytes(value, limit, {.max_depth = kDepth, .max_nodes = kNodes, .node_bytes = 128});
    if (bytes > limit)
        throw http::CapacityError("avatar JSON allocation limit exceeded");
    const auto visit = [&](const auto& self, const Json& node) -> void {
        if (node.is_string())
            check_string(node.get_ref<const std::string&>(), kMaximumImageUriCharacters);
        if (!node.is_structured())
            return;
        if (node.is_array()) {
            if (node.size() > (limit - bytes) / sizeof(Json))
                throw http::CapacityError("avatar array allocation limit exceeded");
            bytes += node.size() * sizeof(Json);
        }
        for (auto entry = node.begin(); entry != node.end(); ++entry) {
            if (node.is_object())
                check_string(entry.key(), kKeyBytes);
            self(self, entry.value());
        }
    };
    visit(visit, value);
}

inline void check_document(const Json& body) {
    json_bytes(body);
    const auto& revision = body.at("revision").get_ref<const std::string&>();
    check_header(revision, kRevisionBytes);
    if (revision.find('"') != std::string::npos)
        throw std::runtime_error("invalid avatar revision");
    for (const auto* side : {"user", "agent"}) {
        const auto& value = body.at(side);
        if (!value.is_null() && !value.is_string() && !value.is_object())
            throw std::invalid_argument("avatar side must be null, string or object");
        json_bytes(value, kSideBytes);
    }
    if (body.contains("sync_token"))
        check_header(body.at("sync_token").get_ref<const std::string&>(), kTokenBytes);
    if (body.contains("identity"))
        check_string(body.at("identity").get_ref<const std::string&>(), kIdentityBytes);
}

inline void check_session(const auth_session::Snapshot& snapshot) {
    check_string(snapshot.server, kIdentityBytes);
    check_string(snapshot.tokens.user_id, kIdentityBytes);
    if (snapshot.server.size() + 1 + snapshot.tokens.user_id.size() > kIdentityBytes)
        throw http::CapacityError("avatar identity limit exceeded");
    check_string(snapshot.tokens.login_token, kMetadataBytes);
    check_string(snapshot.tokens.message_token, kMetadataBytes);
}

inline std::size_t upload_bytes(const std::string& side, const Json& data) {
    if (side != "user" && side != "agent")
        throw std::invalid_argument("avatar side must be user or agent");
    check_string(side, kKeyBytes);
    if (data.is_null())
        return 0;
    if (!data.is_string())
        throw std::invalid_argument("avatar upload must be null or string");
    const auto& text = data.get_ref<const std::string&>();
    check_string(text, kMaximumImageUriCharacters);
    std::size_t serialized = 16; // {"image":"..."} 及少量结构开销。
    for (unsigned char character : text)
        serialized += character < 32 ? 6 : (character == '"' || character == '\\' ? 2 : 1);
    return text.capacity() + 3 * serialized;
}
} // namespace agentluo::avatars_detail
