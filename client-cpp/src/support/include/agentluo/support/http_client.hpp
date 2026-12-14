/**
 * 依赖内核服务契约、libcurl 与标准库，提供 JSON HTTP 请求、错误转换和授权刷新辅助。
 */
#pragma once
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/base.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#include <agentluo/support/detail/curl_handle.hpp>
#include <algorithm>
#include <atomic>
#include <cctype>
#include <charconv>
#include <cstdlib>
#include <curl/curl.h>
#include <exception>
#include <functional>
#include <limits>
#include <map>
#include <memory>
#include <mutex>
#include <string_view>

namespace agentluo::http {
class TransportError : public std::runtime_error {
  public:
    using std::runtime_error::runtime_error;
};
// 容量错误不能作为网络离线错误吞掉，必须传至服务 future。
class CapacityError : public std::length_error {
  public:
    long status{};
    explicit CapacityError(const char* message) : std::length_error(message) {
    }
    explicit CapacityError(const std::string& message) : std::length_error(message) {
    }
};
struct ResponseLimits {
    // 这是单次接收的字节额度，不是进程 RSS 限额；JSON DOM、调用者保留的结果另计。
    // 写盘额度可放大，但缓冲和错误额度保持独立，避免下载配置变成内存分配额度。
    std::size_t body_bytes{1024 * 1024};
    std::size_t buffered_bytes{1024 * 1024};
    std::size_t error_bytes{64 * 1024};
    std::size_t header_bytes{64 * 1024};
};
struct Response {
    long status{};
    std::string bytes;
    std::string content_type;
    std::map<std::string, std::string> headers;
    Json json() const {
        return Json::parse(bytes);
    }
    Json checked() const {
        auto value = Json::parse(bytes, nullptr, false);
        if (value.is_discarded())
            value = Json{{"detail", bytes}};
        if (status < 200 || status >= 300)
            throw ProtocolError(status, value);
        return value;
    }
};
namespace receive_detail {
struct Context {
    Response response;
    ResponseLimits limits;
    std::function<void(std::string_view)> sink;
    const std::atomic<bool>* cancel{};
    std::size_t body_received{}, headers_received{};
    std::exception_ptr error;
    std::function<void(const Response&)> header_sink;
    bool headers_complete{};

    void check_cancelled() const {
        if (cancel && cancel->load())
            throw TransportError("request cancelled");
    }
    std::size_t body_limit() const {
        const bool successful = response.status >= 200 && response.status < 300;
        auto limit = successful ? limits.body_bytes : std::min(limits.body_bytes, limits.error_bytes);
        return successful && sink ? limit : std::min(limit, limits.buffered_bytes);
    }
};
inline std::size_t callback_bytes(std::size_t size, std::size_t count) {
    if (size && count > std::numeric_limits<std::size_t>::max() / size)
        throw CapacityError("HTTP callback byte count overflow");
    return size * count;
}
inline void consume(std::size_t& received, std::size_t count, std::size_t limit, const char* message) {
    if (received > limit || count > limit - received)
        throw CapacityError(message);
    received += count;
}
inline void append_bounded(std::string& destination, std::string_view bytes, std::size_t limit) {
    const auto required = destination.size() + bytes.size();
    if (required > destination.capacity()) {
        // 新旧缓冲在扩容时短暂并存；单个增长目标不超过正文额度，分配器元数据另计。
        const auto capacity = destination.capacity();
        const auto next_capacity = std::max(required, capacity > limit / 2 ? limit : capacity * 2);
        std::string replacement;
        replacement.reserve(next_capacity);
        replacement.append(destination);
        replacement.append(bytes);
        destination.swap(replacement);
    } else {
        destination.append(bytes);
    }
}
inline std::size_t receive_body(char* data, std::size_t size, std::size_t count, void* target) noexcept {
    auto& context = *static_cast<Context*>(target);
    try {
        context.check_cancelled();
        const auto bytes = callback_bytes(size, count);
        // 先计费再调用 sink；当前块与所有已经写出的块共享同一预算。
        consume(context.body_received, bytes, context.body_limit(), "HTTP response byte limit exceeded");
        if (context.response.status >= 200 && context.response.status < 300 && context.sink)
            context.sink({data, bytes});
        else
            append_bounded(context.response.bytes, {data, bytes}, context.body_limit());
        context.check_cancelled();
        return bytes;
    } catch (CapacityError& error) {
        error.status = context.response.status;
        context.error = std::current_exception();
        return 0;
    } catch (...) {
        context.error = std::current_exception();
        return 0;
    }
}
inline std::size_t receive_header(char* data, std::size_t size, std::size_t count, void* target) noexcept {
    auto& context = *static_cast<Context*>(target);
    try {
        context.check_cancelled();
        const auto bytes = callback_bytes(size, count);
        consume(context.headers_received, bytes, context.limits.header_bytes, "HTTP header byte limit exceeded");
        std::string_view line(data, bytes);
        if (line.starts_with("HTTP/")) {
            const auto space = line.find(' ');
            long status{};
            if (space == line.npos || line.size() < space + 4)
                throw TransportError("invalid HTTP status line");
            const auto parsed = std::from_chars(line.data() + space + 1, line.data() + space + 4, status);
            if (parsed.ec != std::errc{} || parsed.ptr != line.data() + space + 4 || status < 100 ||
                (line.size() > space + 4 && !std::isspace(static_cast<unsigned char>(line[space + 4]))))
                throw TransportError("invalid HTTP status line");
            context.response.status = status;
            context.response.headers.clear();
            context.response.content_type.clear();
            context.headers_complete = false;
        } else if ((line == "\r\n" || line == "\n") && !context.headers_complete) {
            context.headers_complete = true;
            if (const auto type = context.response.headers.find("content-type"); type != context.response.headers.end())
                context.response.content_type = type->second;
            if (context.header_sink && context.response.status >= 200 && context.response.status < 300)
                context.header_sink(context.response);
        } else if (const auto colon = line.find(':'); colon != line.npos) {
            std::string key(line.substr(0, colon));
            std::transform(key.begin(), key.end(), key.begin(), [](unsigned char character) {
                return static_cast<char>(std::tolower(character));
            });
            auto value = line.substr(colon + 1);
            while (!value.empty() && (value.front() == ' ' || value.front() == '\t'))
                value.remove_prefix(1);
            while (!value.empty() && (value.back() == '\r' || value.back() == '\n' || value.back() == ' '))
                value.remove_suffix(1);
            if (context.response.headers.size() >= 128 && !context.response.headers.contains(key))
                throw CapacityError("HTTP header field limit exceeded");
            context.response.headers[std::move(key)] = std::string(value);
        }
        return bytes;
    } catch (CapacityError& error) {
        error.status = context.response.status;
        context.error = std::current_exception();
        return 0;
    } catch (...) {
        context.error = std::current_exception();
        return 0;
    }
}
inline void configure(CURL* handle, Context& context) {
    context.check_cancelled();
    curl_easy_setopt(handle, CURLOPT_WRITEFUNCTION, &receive_body);
    curl_easy_setopt(handle, CURLOPT_WRITEDATA, &context);
    curl_easy_setopt(handle, CURLOPT_HEADERFUNCTION, &receive_header);
    curl_easy_setopt(handle, CURLOPT_HEADERDATA, &context);
    if (context.cancel) {
        curl_easy_setopt(handle, CURLOPT_NOPROGRESS, 0L);
        curl_easy_setopt(
            handle, CURLOPT_XFERINFOFUNCTION, +[](void* target, curl_off_t, curl_off_t, curl_off_t, curl_off_t) -> int {
                const auto& state = *static_cast<Context*>(target);
                return state.cancel->load() ? 1 : 0;
            });
        curl_easy_setopt(handle, CURLOPT_XFERINFODATA, &context);
    }
}
inline Response finish(CURL* handle, Context& context, CURLcode result) {
    if (context.error)
        std::rethrow_exception(context.error);
    context.check_cancelled();
    if (result != CURLE_OK)
        throw TransportError(std::string("HTTP transport: ") + curl_easy_strerror(result));
    curl_easy_getinfo(handle, CURLINFO_RESPONSE_CODE, &context.response.status);
    char* content_type = nullptr;
    curl_easy_getinfo(handle, CURLINFO_CONTENT_TYPE, &content_type);
    if (content_type)
        context.response.content_type = content_type;
    return std::move(context.response);
}
}
inline void initialize() {
    // libcurl 全局状态由整个进程共享；模块卸载时绝不能调用 global_cleanup。
    static const bool initialized = [] {
        if (curl_global_init(CURL_GLOBAL_DEFAULT) != CURLE_OK)
            throw std::runtime_error("curl global init");
        return true;
    }();
    (void)initialized;
}
inline std::string encode(std::string_view value) {
    static constexpr char hex[] = "0123456789ABCDEF";
    std::string out;
    for (unsigned char c : value) {
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' ||
            c == '.' || c == '~')
            out += static_cast<char>(c);
        else {
            out += '%';
            out += hex[c >> 4];
            out += hex[c & 15];
        }
    }
    return out;
}
inline std::string base(std::string url) {
    while (!url.empty() && url.back() == '/')
        url.pop_back();
    return url;
}
namespace receive_detail {
inline Response perform(Context& context, const std::string& method, const std::string& url,
                        const std::string& token, long timeout_ms, const std::string& ca_file,
                        const std::string& content_type, std::string_view payload, bool send_payload,
                        bool streaming, const std::vector<std::string>& headers = {}) {
    context.check_cancelled();
    initialize();
    std::unique_ptr<curl_slist, decltype(&curl_slist_free_all)> list(nullptr, curl_slist_free_all);
    auto append = [&](const std::string& header) {
        auto* next = curl_slist_append(list.get(), header.c_str());
        if (!next)
            throw std::bad_alloc();
        list.release();
        list.reset(next);
    };
    if (!streaming)
        append("Accept: application/json");
    if (!token.empty())
        append("Authorization: Bearer " + token);
    if (!content_type.empty())
        append("Content-Type: " + content_type);
    if (streaming)
        append("Expect:");
    for (const auto& header : headers)
        append(header);
    std::unique_ptr<CURL, decltype(&curl_easy_cleanup)> curl(curl_easy_init(), curl_easy_cleanup);
    if (!curl)
        throw TransportError("curl easy init");
    curl_easy_setopt(curl.get(), CURLOPT_URL, url.c_str());
    curl_easy_setopt(curl.get(), CURLOPT_CUSTOMREQUEST, method.c_str());
    curl_easy_setopt(curl.get(), CURLOPT_HTTPHEADER, list.get());
    detail::configure_curl_handle(curl.get(), timeout_ms, std::min(timeout_ms, 3000L), ca_file);
    configure(curl.get(), context);
    if (send_payload) {
        curl_easy_setopt(curl.get(), CURLOPT_POSTFIELDS, payload.empty() ? "" : payload.data());
        curl_easy_setopt(curl.get(), CURLOPT_POSTFIELDSIZE_LARGE, static_cast<curl_off_t>(payload.size()));
    }
    return finish(curl.get(), context, curl_easy_perform(curl.get()));
}
} // namespace receive_detail
inline Response request(std::string method,
                        const std::string& url,
                        const Json& body = nullptr,
                        const std::string& token = {},
                        long timeout_ms = 10000,
                        const std::vector<std::string>& headers = {},
                        const std::string& ca_file = {},
                        ResponseLimits limits = {},
                        const std::atomic<bool>* cancel = nullptr) {
    receive_detail::Context context;
    context.limits = limits;
    context.cancel = cancel;
    context.check_cancelled();
    const auto payload = body.is_null() ? std::string{} : body.dump();
    return receive_detail::perform(context, method, url, token, timeout_ms, ca_file,
                                   body.is_null() ? "" : "application/json", payload, !body.is_null(), false, headers);
}
inline Response authorized(IAuthService& auth,
                           const std::string& method,
                           const std::string& path,
                           Json body = nullptr,
                           bool body_token = false,
                           long timeout_ms = 10000,
                           const std::string& ca_file = {},
                           ResponseLimits limits = {},
                           const std::atomic<bool>* cancel = nullptr) {
    auto tokens = auth.tokens();
    if (!tokens)
        throw std::runtime_error("authentication required");
    for (int attempt = 0;; ++attempt) {
        if (body_token) {
            body["username"] = tokens->user_id;
            body["token"] = tokens->message_token;
        }
        Response response;
        try {
            response = request(
                method, auth.server_url() + path, body, tokens->message_token, timeout_ms, {}, ca_file, limits, cancel);
        } catch (const CapacityError& error) {
            if (error.status != 401 || attempt != 0)
                throw;
            if (cancel && cancel->load())
                throw TransportError("request cancelled");
            tokens = auth.refresh_message_token(tokens->message_token).get();
            continue;
        }
        if (response.status != 401 || attempt != 0)
            return response;
        if (cancel && cancel->load())
            throw TransportError("request cancelled");
        tokens = auth.refresh_message_token(tokens->message_token).get();
    }
}
}
