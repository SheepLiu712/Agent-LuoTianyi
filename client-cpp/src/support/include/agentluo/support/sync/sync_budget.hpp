/**
 * 依赖同步类型与哈希工具；两种存储后端共用正文、恢复快照及回执容量规则。
 */
#pragma once
#include <agentluo/contracts/message.hpp>
#include <agentluo/contracts/sync.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <stdexcept>
#include <string>
#include <agentluo/support/sync/bounded_executor.hpp>
#include <agentluo/support/async_service.hpp>
#include <agentluo/support/storage_utils.hpp>
#include <agentluo/support/sync/message_mapping.hpp>
#include <openssl/evp.h>

namespace agentluo::sync_budget {
inline std::size_t json_bytes(const Json& value, std::size_t limit = 12 * 1024 * 1024) {
    auto add = [limit](std::size_t left, std::size_t right) {
        return right > limit - std::min(left, limit) ? limit + 1 : left + right;
    };
    auto visit = [&](auto& self, const Json& node, unsigned depth) -> std::size_t {
        if (depth > 64)
            return limit + 1;
        std::size_t bytes = sizeof(Json);
        if (node.is_string())
            return add(bytes, node.get_ref<const std::string&>().capacity());
        if (node.is_array()) {
            bytes = add(bytes, node.get_ref<const Json::array_t&>().capacity() * sizeof(Json));
            for (const auto& item : node) {
                bytes = add(bytes, self(self, item, depth + 1));
                if (bytes > limit)
                    return bytes;
            }
        } else if (node.is_object()) {
            for (auto iterator = node.begin(); iterator != node.end(); ++iterator) {
                bytes = add(bytes, iterator.key().capacity() + 128);
                bytes = add(bytes, self(self, iterator.value(), depth + 1));
                if (bytes > limit)
                    return bytes;
            }
        }
        return bytes;
    };
    return visit(visit, value, 0);
}
inline std::string semantics_hash(const Json& body) {
    // 逐节点哈希，不复制图片正文，也不构造完整 JSON 序列化临时串。
    std::unique_ptr<EVP_MD_CTX, decltype(&EVP_MD_CTX_free)> context(EVP_MD_CTX_new(), EVP_MD_CTX_free);
    if (!context || EVP_DigestInit_ex(context.get(), EVP_sha256(), nullptr) != 1)
        throw std::runtime_error("cannot initialize pending digest");
    auto append = [&](std::string_view bytes) {
        const auto length = std::to_string(bytes.size()) + ":";
        if (EVP_DigestUpdate(context.get(), length.data(), length.size()) != 1 ||
            EVP_DigestUpdate(context.get(), bytes.data(), bytes.size()) != 1)
            throw std::runtime_error("cannot update pending digest");
    };
    const bool image = body.is_object() && body.value("type", "") == "user_image";
    auto visit = [&](auto& self, const Json& node, unsigned depth, bool payload) -> void {
        if (depth > 64)
            throw std::length_error("MEMORY_BUDGET_EXCEEDED: pending nesting");
        // SQLite round-trips non-negative integer literals as unsigned JSON numbers.
        auto type = node.type();
        if (type == Json::value_t::number_integer && node.get<std::int64_t>() >= 0)
            type = Json::value_t::number_unsigned;
        append(std::to_string(static_cast<int>(type)));
        if (node.is_object()) {
            for (auto iterator = node.begin(); iterator != node.end(); ++iterator) {
                if (depth == 0 && (iterator.key() == "client_created_at_ms" || iterator.key() == "_auth_owner" ||
                                   iterator.key() == "retry_count" || iterator.key() == "sent_at_ms"))
                    continue;
                if (image && payload && iterator.key() == "image_client_path")
                    continue;
                append(iterator.key());
                self(self, iterator.value(), depth + 1, depth == 0 && iterator.key() == "payload");
            }
        } else if (node.is_array()) {
            for (const auto& item : node)
                self(self, item, depth + 1, false);
        } else if (node.is_string())
            append(node.get_ref<const std::string&>());
        else
            append(node.dump());
        append("end");
    };
    visit(visit, body, 0, false);
    unsigned char digest[EVP_MAX_MD_SIZE]{};
    unsigned length{};
    if (EVP_DigestFinal_ex(context.get(), digest, &length) != 1)
        throw std::runtime_error("cannot finish pending digest");
    static constexpr char digits[] = "0123456789abcdef";
    std::string result;
    for (unsigned index = 0; index < length; ++index) {
        result += digits[digest[index] >> 4];
        result += digits[digest[index] & 15];
    }
    return result;
}
struct Limits {
    std::size_t pending_bytes, pending_count, confirmed_bytes, confirmed_count, history_bytes, media_count;
    explicit Limits(const Json& config)
        : pending_bytes(config.value("max_pending_bytes", std::size_t{9 * 1024 * 1024})),
          pending_count(config.value("max_pending_requests", std::size_t{64})),
          confirmed_bytes(config.value("max_confirmed_bytes", std::size_t{64 * 1024})),
          confirmed_count(config.value("max_confirmed_requests", std::size_t{128})),
          history_bytes(config.value("max_history_bytes", std::size_t{1024 * 1024})),
          media_count(config.value("max_media_files", std::size_t{128})) {
        if (!pending_bytes || pending_bytes > 9 * 1024 * 1024 || !pending_count || pending_count > 4096 ||
            !confirmed_bytes || confirmed_bytes > 1024 * 1024 || !confirmed_count || confirmed_count > 4096 ||
            !history_bytes || history_bytes > 16 * 1024 * 1024 || !media_count || media_count > 4096)
            throw std::invalid_argument("invalid sync memory limits");
        if (pending_bytes + confirmed_bytes + 1024 > 10 * 1024 * 1024)
            throw std::invalid_argument("pending recovery exceeds in-flight memory budget");
    }
};
inline std::size_t request_bytes(const PendingRequest& request) {
    return request.request_id.capacity() + request.epoch.capacity() + json_bytes(request.body) +
           json_bytes(request.receipt) + 256;
}
// Allocation-free upper bound for a JSON DOM before parsing a database body.
// Escapes can only shrink strings. Per-token slack covers tree nodes, string
// objects and array growth; the serialized input and lexer scratch are separate.
inline std::size_t parsed_json_bound(std::string_view text, std::size_t limit) {
    std::size_t bytes = sizeof(Json);
    auto add = [&](std::size_t amount) {
        if (amount > limit - std::min(bytes, limit))
            throw std::length_error("MEMORY_BUDGET_EXCEEDED: pending recovery JSON");
        bytes += amount;
    };
    unsigned depth{};
    for (std::size_t index = 0; index < text.size();) {
        const auto ch = text[index++];
        if (ch == '"') {
            const auto begin = index;
            while (index < text.size()) {
                const auto next = text[index++];
                if (next == '\\' && index < text.size())
                    ++index;
                else if (next == '"')
                    break;
            }
            // The parser may move a geometrically grown lexer string into the DOM.
            add(2 * (index - begin) + 256);
        } else if (ch == '{' || ch == '[') {
            if (++depth > 64)
                throw std::length_error("MEMORY_BUDGET_EXCEEDED: pending recovery nesting");
            add(256);
        } else if (ch == '}' || ch == ']') {
            if (depth)
                --depth;
        } else if (ch == '-' || (ch >= '0' && ch <= '9') || ch == 't' || ch == 'f' || ch == 'n') {
            add(128);
            while (index < text.size() && text[index] != ',' && text[index] != ']' &&
                   text[index] != '}' && text[index] != ' ' && text[index] != '\n' &&
                   text[index] != '\r' && text[index] != '\t')
                ++index;
        }
    }
    return bytes;
}
inline std::size_t message_bytes(const ChatMessageItem& item) {
    auto bytes = json_bytes(item.data) + item.text.capacity() + item.uuid.capacity() + item.role.capacity() +
                 item.type.size() + item.history_epoch.size() + item.client_msg_id.size() + 1024;
    for (const auto& medium : item.media_refs)
        bytes += estimate_retained_json_bytes(medium.metadata) + medium.download_url.size() + medium.mime_type.size() +
                 medium.purpose.size() + medium.sha256.size() + 256;
    return bytes;
}
inline void validate_identity(const PendingRequest& request) {
    if (request.request_id.empty() || request.request_id.size() > 256 || request.epoch.size() > 256)
        throw std::invalid_argument("invalid pending identity length");
}
} // 命名空间 agentluo::sync_budget
