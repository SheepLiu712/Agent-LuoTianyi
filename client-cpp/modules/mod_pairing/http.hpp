#pragma once

#include <system_error>
#include <cstddef>
#include <cctype>
#include <charconv>
#include <map>
#include <stdexcept>
#include <string>

namespace agentluo::pairing_detail {
inline constexpr std::size_t kMaxRequestLineBytes = 1024;
inline constexpr std::size_t kMaxHeaderBytes = 8192;
// 当前配对契约只有六位码和可选的 64 字节令牌，保留 JSON 空白及浏览器头余量。
inline constexpr std::size_t kMaxBodyBytes = 4096;
struct HttpRequest {
    std::string method_, path_, body_;
    std::map<std::string, std::string> headers_;
};
inline std::string trim(std::string text) {
    const auto first = text.find_first_not_of(" \t"), last = text.find_last_not_of(" \t");
    return first == std::string::npos ? "" : text.substr(first, last - first + 1);
}
inline std::string lowercase(std::string value) {
    for (char& character : value)
        character = static_cast<char>(std::tolower(static_cast<unsigned char>(character)));
    return value;
}
inline void parse_request_target(const std::string& line, HttpRequest& request) {
    const auto method_end = line.find(' '),
               target_end = line.find(' ', method_end == std::string::npos ? 0 : method_end + 1);
    if (method_end == std::string::npos || target_end == std::string::npos || line.substr(target_end + 1) != "HTTP/1.1")
        throw std::invalid_argument("request line");
    request.method_ = line.substr(0, method_end);
    request.path_ = line.substr(method_end + 1, target_end - method_end - 1);
    if (request.path_.empty() || request.path_.front() != '/')
        throw std::invalid_argument("request target");
}

inline void parse_request_headers(const std::string& input, std::size_t first, std::size_t end, HttpRequest& request) {
    for (std::size_t position = first + 2; position < end;) {
        const auto next = input.find("\r\n", position), colon = input.find(':', position);
        if (colon == std::string::npos || colon >= next || colon == position)
            throw std::invalid_argument("header");
        auto name = lowercase(input.substr(position, colon - position));
        for (unsigned char character : name)
            if (!std::isalnum(character) && character != '-')
                throw std::invalid_argument("header name");
        auto value = trim(input.substr(colon + 1, next - colon - 1));
        for (unsigned char character : value)
            if (character < 32 || character == 127)
                throw std::invalid_argument("header value");
        if (!request.headers_.emplace(name, value).second)
            throw std::invalid_argument("duplicate header");
        position = next + 2;
    }
}

inline std::size_t request_body_size(const HttpRequest& request) {
    if (request.headers_.contains("transfer-encoding") || request.headers_.contains("expect"))
        throw std::invalid_argument("unsupported framing");
    std::size_t size = 0;
    if (const auto found = request.headers_.find("content-length"); found != request.headers_.end()) {
        const auto& length_text = found->second;
        const auto result = std::from_chars(length_text.data(), length_text.data() + length_text.size(), size);
        if (result.ec != std::errc{} || result.ptr != length_text.data() + length_text.size() || length_text.empty() ||
            size > kMaxBodyBytes)
            throw std::length_error("body limit");
    }
    return size;
}

// 仅请求尚未收全时返回 false；非法或超限的帧由上层关闭连接。
inline bool parse_http(const std::string& input, HttpRequest& request) {
    const auto first = input.find("\r\n"), end = input.find("\r\n\r\n");
    if ((first == std::string::npos ? input.size() : first) > kMaxRequestLineBytes)
        throw std::length_error("request line limit");
    if (end == std::string::npos) {
        if (input.size() > kMaxHeaderBytes)
            throw std::length_error("header limit");
        return false;
    }
    if (end + 4 > kMaxHeaderBytes)
        throw std::length_error("header limit");
    parse_request_target(input.substr(0, first), request);
    parse_request_headers(input, first, end, request);
    const auto size = request_body_size(request);
    if (input.size() < end + 4 + size)
        return false;
    if (input.size() != end + 4 + size)
        throw std::invalid_argument("pipelining not supported");
    request.body_ = input.substr(end + 4, size);
    return true;
}
inline std::string response(int status, const std::string& body, const std::string& type = "application/json") {
    const char* reason = status == 200   ? "OK"
                         : status == 401 ? "Unauthorized"
                         : status == 403 ? "Forbidden"
                         : status == 404 ? "Not Found"
                         : status == 429 ? "Too Many Requests"
                         : status == 503 ? "Unavailable"
                                         : "Bad Request";
    return "HTTP/1.1 " + std::to_string(status) + " " + reason + "\r\nContent-Type: " + type +
           "; charset=utf-8\r\nContent-Length: " + std::to_string(body.size()) +
           "\r\nConnection: close\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer"
           "\r\nX-Content-Type-Options: nosniff\r\nContent-Security-Policy: default-src 'none'; "
           "script-src 'unsafe-inline'; connect-src 'self'; form-action 'self'; frame-ancestors 'none'\r\n\r\n" +
           body;
}
} // namespace agentluo::pairing_detail
