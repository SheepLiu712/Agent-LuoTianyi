/**
 * 依赖同步服务类型与 HTTP 工具；负责存储后端共用语义的请求编码、响应校验和消息转换。
 */
#pragma once
#include <agentluo/contracts/message.hpp>
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <optional>
#include <stdexcept>
#include <string>
#include <utility>
#include <agentluo/support/sync/session.hpp>
#include <agentluo/support/sync/history_validator.hpp>
#include <agentluo/support/atomic_file.hpp>
#include <agentluo/support/http_stream.hpp>
#include <algorithm>

namespace agentluo::sync_wire {
inline constexpr std::uint64_t kBytesPerMib = 1024 * 1024;
inline constexpr std::size_t kHistoryPageCount = 50;

inline std::string history_path(const std::string& character,
                                const std::string& epoch,
                                std::int64_t after_index,
                                std::int64_t through_index,
                                std::size_t count) {
    return "/history?protocol_version=2&character_id=" + http::encode(character) +
           "&history_epoch=" + http::encode(epoch) + "&after_index=" + std::to_string(after_index) +
           "&through_index=" + std::to_string(through_index) +
           "&limit=" + std::to_string(std::min(count, kHistoryPageCount)) + "&direction=desc";
}

inline Json committed_body(const ChatMessageItem& item) {
    Json body = item.data;
    body["uuid"] = item.uuid;
    body["index"] = item.chat_index;
    if (!body.contains("content"))
        body["content"] = item.text;
    if (!body.contains("source"))
        body["source"] = item.role;
    if (!body.contains("type"))
        body["type"] = item.type.empty() ? "text" : item.type;
    if (!body.contains("timestamp"))
        body["timestamp"] = item.timestamp;
    if (!body.contains("client_request_id") || (body.at("client_request_id").is_null() && !item.client_msg_id.empty()))
        body["client_request_id"] = item.client_msg_id;
    if (!body.contains("media")) {
        body["media"] = Json::array();
        for (const auto& reference : item.media_refs) {
            Json medium = reference.metadata;
            medium["purpose"] = reference.purpose;
            medium["mime_type"] = reference.mime_type;
            medium["byte_length"] = reference.size_bytes;
            body["media"].push_back(std::move(medium));
        }
    }
    return body;
}

struct DownloadedMedia {
    std::string path_;
    std::string extension_;
    std::size_t size_bytes_{};
    // Bound downloads stay temporary until metadata and file can be committed under the same guard.
    std::unique_ptr<AtomicFile> staged_file_;
};
inline constexpr std::size_t kDefaultMediaDownloadBytes = 64 * 1024 * 1024;
inline constexpr std::size_t kMaximumMediaDownloadBytes = 512 * 1024 * 1024;

inline std::string media_extension(const std::string& content_type) {
    const auto mime = content_type.substr(0, content_type.find(';'));
    if (mime == "image/png")
        return "png";
    if (mime == "image/jpeg")
        return "jpg";
    if (mime == "image/webp")
        return "webp";
    if (mime == "image/gif")
        return "gif";
    if (mime == "audio/mp4")
        return "m4a";
    if (mime == "audio/wav")
        return "wav";
    return "bin";
}

inline std::optional<DownloadedMedia>
download_media(IAuthService& auth,
               const std::string& character,
               const std::string& epoch,
               const std::string& uuid,
               const std::string& purpose,
               long timeout_ms,
               const std::string& ca_file,
               const std::function<std::string(const std::string&)>& path_for_extension,
               std::size_t maximum_bytes,
               const std::atomic<bool>* cancel,
               const std::shared_ptr<auth_session::State>& session,
               const auth_session::Snapshot& snapshot) {
    if (uuid.empty() || uuid.size() > 256)
        throw std::invalid_argument("invalid media identity");
    const Json query{{"character_id", character},
                     {"history_epoch", epoch},
                     {"items", Json::array({{{"message_uuid", uuid}, {"purpose", purpose}}})}};
    const auto status = sync_session::authorized(auth, session, snapshot, "POST", "/media/status", query,
                                                 timeout_ms, ca_file, cancel).checked();
    if (!sync_contract::validate_media_status(status, epoch, uuid, purpose))
        return std::nullopt;
    const auto path = "/media/messages/" + http::encode(uuid) + "/" + http::encode(purpose) +
                      "?character_id=" + http::encode(character) + "&history_epoch=" + http::encode(epoch);
    auto tokens = sync_session::credentials(auth, session, snapshot);
    auto check_session = [&] {
        auto lock = sync_session::guard(auth, session, snapshot);
    };
    for (int attempt = 0;; ++attempt) {
        DownloadedMedia medium;
        std::unique_ptr<AtomicFile> file;
        http::Response response;
        try {
            response = http::stream_request(
                "GET",
                snapshot.server + path,
                {},
                {},
                tokens.message_token,
                timeout_ms,
                [&](std::string_view bytes) {
                    check_session();
                    if (!file)
                        throw std::runtime_error("media response headers missing");
                    file->write(bytes);
                    medium.size_bytes_ += bytes.size();
                },
                cancel,
                ca_file,
                {.body_bytes = maximum_bytes},
                [&](const http::Response& headers) {
                    check_session();
                    medium.extension_ = media_extension(headers.content_type);
                    medium.path_ = path_for_extension(medium.extension_);
                    file = std::make_unique<AtomicFile>(medium.path_);
                });
        } catch (const http::CapacityError& error) {
            if (error.status != 401 || attempt != 0)
                throw;
            tokens = sync_session::refresh(auth, session, snapshot, tokens.message_token);
            continue;
        } catch (...) {
            check_session();
            throw;
        }
        check_session();
        if (cancel && cancel->load())
            throw http::TransportError("request cancelled");
        if (response.status == 401 && attempt == 0) {
            tokens = sync_session::refresh(auth, session, snapshot, tokens.message_token);
            continue;
        }
        if (response.status < 200 || response.status >= 300)
            response.checked();
        if (!file)
            throw std::runtime_error("media response headers missing");
        check_session();
        medium.staged_file_ = std::move(file);
        return medium;
    }
}
} // 命名空间 agentluo::sync_wire
