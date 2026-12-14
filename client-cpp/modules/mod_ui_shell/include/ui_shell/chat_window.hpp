/**
 * 聊天正文只在有界窗口中持有；历史游标与值快照使用轻量投影。
 */
#pragma once
#include <agentluo/contracts/message.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <cstdint>
#include <stdexcept>
#include <string>
#include <utility>
#include "memory_budget.hpp"
#include <algorithm>
#include <iterator>
#include <list>

namespace agentluo::ui_shell {
class ChatWindow {
  public:
    static constexpr std::size_t kMaxBytes = 512 * 1024;
    static constexpr std::size_t kHistoryBytes = 32 * 1024;
    static constexpr std::size_t kWindowBytes = kMaxBytes - kHistoryBytes;
    static constexpr std::size_t kMaxMessages = 200;
    static constexpr std::size_t kMaxTextBytes = 256 * 1024;
    static constexpr std::size_t kMaxPendingTextBytes = kMaxUiFieldBytes;
    static constexpr std::size_t kPreviewBytes = 2048;
    static constexpr std::size_t kSnapshotBytes = kMaxBytes;

  private:
    struct Lease {
        std::size_t& used;
        std::size_t bytes{};
        explicit Lease(std::size_t& used) : used(used) {
        }
        Lease(const Lease&) = delete;
        Lease& operator=(const Lease&) = delete;
        ~Lease() {
            used -= bytes;
        }
        void resize(std::size_t next) {
            if (next > kWindowBytes - (used - bytes))
                throw std::length_error("GUI chat byte budget exhausted");
            used = used - bytes + next;
            bytes = next;
        }
    };
    struct Row {
        Lease lease;
        Json value;
        explicit Row(std::size_t& used) : lease(used) {
        }
    };
    // 必须早于 rows_ 构造、晚于其析构，lease 在所有删除路径自动归还。
    std::size_t used_{};
    std::list<Row> rows_;

    static bool same(const Json& left, const Json& right) {
        const auto matches = [&](const char* key) {
            const auto& id = left.at(key).get_ref<const std::string&>();
            return !id.empty() && id == right.at(key).get_ref<const std::string&>();
        };
        return matches("client_msg_id") || matches("uuid") ||
               (left.at("index").get<std::int64_t>() > 0 && left.at("index") == right.at("index"));
    }
    static bool retryable(const Json& value) {
        const auto status = value.value("state", "");
        return value.value("index", std::int64_t{}) <= 0 &&
               (status == "sending" || (status == "failed" && value.value("type", "") == "text")) &&
               value.value("role", "") == "user";
    }
    static std::size_t cost(const Json& value) {
        // 为本地失败反馈预留空间，饱和时完成发送也能写入错误并继续重试。
        std::size_t feedback = 0;
        if (retryable(value)) {
            const auto error = value.find("error");
            const auto error_bytes = error == value.end() ? 0 : json_memory_cost(*error, 4096) + 128;
            feedback = error_bytes < 2048 ? 2048 - error_bytes : 0;
        }
        const auto overhead = 128 + feedback;
        return json_memory_cost(value, kWindowBytes - overhead, kMaxTextBytes) + overhead;
    }
    void make_room(std::size_t bytes, const Row* replacing, bool keep_oldest) {
        const auto available = [&] {
            return kWindowBytes - used_ + (replacing ? replacing->lease.bytes : 0);
        };
        const auto needs_room = [&] {
            return bytes > available() || (!replacing && rows_.size() >= kMaxMessages);
        };
        // 先核实可回收容量，拒绝新消息时不破坏本地未发送消息。
        std::size_t reclaimable = available(), candidates = 0;
        for (const auto& row : rows_)
            if (&row != replacing && !retryable(row.value)) {
                reclaimable += row.lease.bytes;
                ++candidates;
            }
        if (bytes > reclaimable || (!replacing && rows_.size() >= kMaxMessages && candidates == 0))
            throw std::length_error("GUI chat byte budget exhausted; pending messages retained");
        while (needs_room()) {
            auto discard = rows_.end();
            for (auto it = rows_.begin(); it != rows_.end(); ++it) {
                if (&*it == replacing || retryable(it->value))
                    continue;
                if (discard == rows_.end() ||
                    (it->value.at("index").get<std::int64_t>() > 0 &&
                     discard->value.at("index").get<std::int64_t>() <= 0) ||
                    (keep_oldest && it->value.at("index").get<std::int64_t>() > 0))
                    discard = it;
            }
            rows_.erase(discard);
        }
    }
    static std::string preview(const std::string& text, std::size_t limit) {
        auto end = std::min(text.size(), limit);
        // UTF-8 预览不能截在多字节字符中间。
        if (end < text.size())
            while (end && (static_cast<unsigned char>(text[end]) & 0xc0) == 0x80)
                --end;
        return text.substr(0, end);
    }
    template <class Callback> void edit(Row& row, Callback callback) {
        Json metadata = Json::object();
        for (auto field = row.value.begin(); field != row.value.end(); ++field)
            if (field.key() != "text")
                metadata[field.key()] = field.value();
        metadata["text"] = "";
        callback(metadata);
        const auto old_capacity = row.value.at("text").get_ref<const std::string&>().capacity();
        const auto empty_capacity = metadata.at("text").get_ref<const std::string&>().capacity();
        const auto bytes = cost(metadata) + (old_capacity > empty_capacity ? old_capacity - empty_capacity : 0);
        make_room(bytes, &row, false);
        row.lease.resize(bytes);
        metadata["text"].get_ref<std::string&>().swap(row.value["text"].get_ref<std::string&>());
        row.value = std::move(metadata);
        row.lease.resize(cost(row.value));
    }

  public:
    ChatWindow() = default;
    ChatWindow(const ChatWindow&) = delete;
    ChatWindow& operator=(const ChatWindow&) = delete;
    std::size_t bytes() const {
        return used_;
    }
    std::size_t size() const {
        return rows_.size();
    }
    void clear() {
        rows_.clear();
    }
    std::int64_t first_committed() const {
        for (const auto& row : rows_)
            if (const auto index = row.value.at("index").get<std::int64_t>(); index > 0)
                return index;
        return 0;
    }
    static void validate(const ChatMessageItem& item) {
        // 在构造 JSON 副本之前限制输入字符串容量；不复制提供方 data 中的正文或元数据。
        for (const auto* field : {&item.uuid, &item.client_msg_id, &item.role, &item.type, &item.delivery_state})
            if (field->capacity() > kMaxUiFieldBytes)
                throw std::length_error("GUI chat metadata exceeds byte budget");
        if (item.text.capacity() > kMaxTextBytes)
            throw std::length_error("GUI chat text exceeds byte budget");
        if (item.chat_index <= 0 && item.role == "user" &&
            (item.delivery_state == "sending" || item.delivery_state == "failed") &&
            item.text.capacity() > kMaxPendingTextBytes)
            throw std::length_error("GUI pending chat text exceeds action byte budget");
    }
    void merge(const ChatMessageItem& item, bool keep_oldest = false) {
        validate(item);
        Json incoming{{"uuid", item.uuid}, {"index", item.chat_index}, {"role", item.role},
                      {"type", item.type}, {"text", ""}, {"timestamp", item.timestamp},
                      {"client_msg_id", item.client_msg_id}, {"state", item.delivery_state}};
        if (item.delivery_state == "failed") {
            const auto error = item.data.find("error");
            incoming["error"] = error != item.data.end() && error->is_string()
                                    ? preview(error->get_ref<const std::string&>(), 1024)
                                    : "message send failed";
        }
        auto found = std::find_if(rows_.begin(), rows_.end(), [&](const Row& row) {
            return same(row.value, incoming);
        });
        if (found != rows_.end()) {
            const auto previous = found->value.value("state", "");
            const bool local = !item.delivery_state.empty() && item.uuid == item.client_msg_id;
            const bool committed = found->value.at("uuid") != found->value.at("client_msg_id") && previous == "sent";
            if (local) {
                if (!committed)
                    complete(item.client_msg_id, item.delivery_state, incoming.value("error", ""));
                return;
            }
            if (item.client_msg_id.empty())
                incoming["client_msg_id"] = found->value.at("client_msg_id");
            if (item.timestamp <= 0)
                incoming["timestamp"] = found->value.at("timestamp");
            if (!previous.empty() && item.delivery_state.empty())
                incoming["state"] = "sent";
            if (incoming.at("state") != "failed")
                incoming.erase("error");
        }
        // 同一确认包可能同时命中临时 ID 和服务器 UUID，先删除重复行。
        for (auto it = rows_.begin(); it != rows_.end();)
            if (it != found && same(it->value, incoming)) {
                if (!it->value.value("state", "").empty() && item.delivery_state.empty()) {
                    incoming["state"] = "sent";
                    incoming.erase("error");
                }
                it = rows_.erase(it);
            } else
                ++it;
        // 容量预检在复制正文之前执行；替换只计一次，删除重复项自动释放其 lease。
        const auto empty_capacity = incoming.at("text").get_ref<const std::string&>().capacity();
        const auto bytes = cost(incoming) +
                           (item.text.capacity() > empty_capacity ? item.text.capacity() - empty_capacity : 0);
        make_room(bytes, found == rows_.end() ? nullptr : &*found, keep_oldest);
        incoming["text"] = item.text;
        if (found == rows_.end()) {
            rows_.emplace_back(used_);
            found = std::prev(rows_.end());
        }
        found->lease.resize(cost(incoming));
        found->value = std::move(incoming);
        rows_.sort([](const Row& left, const Row& right) {
            const auto a = left.value.at("index").get<std::int64_t>();
            const auto b = right.value.at("index").get<std::int64_t>();
            return a > 0 && (b <= 0 || a < b);
        });
    }
    std::string retry(const std::string& uuid, const std::string& text) {
        for (auto& row : rows_)
            if (row.value.at("uuid") == uuid) {
                if (!retryable(row.value) || row.value.at("state") != "failed" || row.value.at("role") != "user" ||
                    row.value.at("type") != "text" || row.value.at("text") != text)
                    break;
                const auto id = row.value.value("client_msg_id", "");
                const auto client_id = id.empty() ? uuid : id;
                edit(row, [&](Json& value) {
                    value["client_msg_id"] = client_id;
                    value["state"] = "sending";
                    value.erase("error");
                });
                return client_id;
            }
        throw std::invalid_argument("retry_of must identify a failed user text with the same text");
    }
    void bind(const std::string& uuid, const std::string& previous_id, const std::string& client_id) {
        if (client_id.capacity() > kMaxUiFieldBytes)
            throw std::length_error("GUI chat client ID exceeds byte budget");
        for (auto& row : rows_)
            if (row.value.at("uuid") == uuid) {
                edit(row, [&](Json& value) {
                    if (value.at("uuid") == previous_id)
                        value["uuid"] = client_id;
                    value["client_msg_id"] = client_id;
                });
                break;
            }
    }
    void complete(const std::string& client_id, const std::string& status, const std::string& error) {
        for (auto& row : rows_)
            if (row.value.at("client_msg_id") == client_id) {
                if (status == "failed" && (row.value.at("state") == "sent" ||
                                          row.value.at("index").get<std::int64_t>() > 0))
                    return;
                edit(row, [&](Json& value) {
                    value["state"] = status;
                    if (error.empty())
                        value.erase("error");
                    else
                        value["error"] = preview(error, 1024);
                });
                return;
            }
    }
    Json snapshot() const {
        Json result = Json::array();
        result.get_ref<Json::array_t&>().reserve(rows_.size());
        std::size_t remaining = kSnapshotBytes;
        for (const auto& row : rows_) {
            Json item = Json::object();
            for (auto field = row.value.begin(); field != row.value.end(); ++field) {
                if (field.key() != "text")
                    item[field.key()] = field.value();
                else {
                    const auto& text = field->get_ref<const std::string&>();
                    // 短正文完整保留；长正文至少减少 1 KiB，覆盖投影标记的 JSON 成本。
                    const auto limit = retryable(row.value)
                                           ? text.size()
                                           : (text.size() > kPreviewBytes ? kPreviewBytes / 2 : kPreviewBytes);
                    item["text"] = preview(text, limit);
                    if (text.size() > item["text"].get_ref<const std::string&>().size()) {
                        item["text_truncated"] = true;
                        item["text_bytes"] = text.size();
                    }
                }
            }
            const auto bytes = cost(item);
            if (bytes > remaining)
                throw std::length_error("GUI chat snapshot exceeds byte budget");
            remaining -= bytes;
            result.push_back(std::move(item));
        }
        return result;
    }
};
} // 命名空间 agentluo::ui_shell
