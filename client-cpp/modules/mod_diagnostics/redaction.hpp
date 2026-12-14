#pragma once
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <utility>
#include <algorithm>
#include <cctype>
#include <regex>
#include <string>
namespace agentluo::diagnostics_detail {
constexpr std::size_t kMaxLogRedactionInputBytes = 8 * 1024;
inline bool secret_log_key(std::string key) {
    std::transform(key.begin(), key.end(), key.begin(), [](unsigned char c) {
        return static_cast<char>(std::tolower(c));
    });
    return key == "token" || key == "login_token" || key == "message_token" || key == "sync_token" ||
           key == "password" || key == "new_password" || key == "api_key" || key == "x-avatar-token";
}

inline std::size_t log_string_end(const std::string& text, std::size_t start) {
    for (auto i = start + 1; i < text.size(); ++i) {
        if (text[i] == '\\') {
            if (++i == text.size())
                break;
        } else if (text[i] == '"') {
            return i + 1;
        }
    }
    return text.size();
}

inline std::size_t log_value_end(const std::string& text, std::size_t start) {
    if (start == text.size())
        return start;
    if (text[start] == '"')
        return log_string_end(text, start);
    if (text[start] == '{' || text[start] == '[') {
        std::size_t depth = 0;
        for (auto i = start; i < text.size(); ++i) {
            if (text[i] == '"') {
                i = log_string_end(text, i) - 1;
            } else if (text[i] == '{' || text[i] == '[') {
                ++depth;
            } else if ((text[i] == '}' || text[i] == ']') && --depth == 0) {
                return i + 1;
            }
        }
        return text.size();
    }
    return text.find_first_of(",}]\r\n", start);
}

inline std::string redact_log_text(std::string text, unsigned depth) {
    // 对异常深的编码直接隐藏，避免递归耗尽栈或留下未处理的内层凭据。
    if (depth >= 16)
        return "[REDACTED]";
    using agentluo::Json;
    if (text.find("\\\"") != std::string::npos) {
        auto encoded = Json::parse("\"" + text + "\"", nullptr, false);
        if (encoded.is_string()) {
            auto clean = redact_log_text(encoded.get<std::string>(), depth + 1);
            auto escaped = Json(clean).dump(-1, ' ', false, Json::error_handler_t::replace);
            return escaped.substr(1, escaped.size() - 2);
        }
    }
    // 日志可能在普通字符串中途截断或拼接，先逐位置识别键，避免前方坏引号使扫描失步。
    std::string fields;
    for (std::size_t i = 0; i < text.size();) {
        if (text[i] == '"' && (i == 0 || text[i - 1] != '\\')) {
            const auto end = log_string_end(text, i);
            const auto key = Json::parse(text.substr(i, end - i), nullptr, false);
            const auto colon = text.find_first_not_of(" \t\r\n", end);
            if (key.is_string() && secret_log_key(key.get<std::string>()) && colon != std::string::npos &&
                text[colon] == ':') {
                auto start = text.find_first_not_of(" \t\r\n", colon + 1);
                if (start == std::string::npos)
                    start = text.size();
                fields += text.substr(i, start - i) + "\"[REDACTED]\"";
                i = std::min(log_value_end(text, start), text.size());
                continue;
            }
        }
        fields += text[i++];
    }
    text = std::move(fields);
    static const std::regex kBearer(R"rx(\bBearer[ \t]+[^\s"'<>;,}\\]+)rx", std::regex::icase);
    std::string result;
    for (std::size_t i = 0; i < text.size();) {
        if (text[i] != '"') {
            const auto next = text.find('"', i);
            const auto end = next == std::string::npos ? text.size() : next;
            result += std::regex_replace(text.substr(i, end - i), kBearer, "Bearer [REDACTED]");
            i = end;
            continue;
        }
        const auto end = log_string_end(text, i);
        const auto raw = text.substr(i, end - i);
        auto value = Json::parse(raw, nullptr, false);
        auto next = text.find_first_not_of(" \t\r\n", end);
        if (value.is_string() && next != std::string::npos && text[next] == ':' &&
            secret_log_key(value.get<std::string>())) {
            auto start = text.find_first_not_of(" \t\r\n", next + 1);
            if (start == std::string::npos)
                start = text.size();
            result += text.substr(i, start - i) + "\"[REDACTED]\"";
            i = std::min(log_value_end(text, start), text.size());
        } else {
            if (value.is_string()) {
                const auto decoded = value.get<std::string>();
                const auto clean = redact_log_text(decoded, depth + 1);
                result += clean == decoded ? raw : Json(clean).dump(-1, ' ', false, Json::error_handler_t::replace);
            } else {
                // 无法解析的编码字符串可能在任意层被截断；不能把其中的 secret 原样导出。
                result += raw.find("\\\"") == std::string::npos ? std::regex_replace(raw, kBearer, "Bearer [REDACTED]")
                                                                : "\"[REDACTED]\"";
            }
            i = end;
        }
    }
    return result;
}

inline std::string redact_log_sensitive(std::string text) {
    if (text.size() > kMaxLogRedactionInputBytes)
        return "[REDACTED: oversized log field]";
    return redact_log_text(std::move(text), 0);
}

} // namespace agentluo::diagnostics_detail
