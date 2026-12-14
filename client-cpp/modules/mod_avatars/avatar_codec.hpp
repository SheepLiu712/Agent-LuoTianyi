#pragma once
#include "validation.hpp"
#include <agentluo/contracts/avatars.hpp>
#include <optional>
#include <string_view>
#include <utility>

namespace agentluo::avatars_detail {
// 先 SAX 预检再构造 DOM：解析回调的 object_end/value 检查已太晚，不能阻止宽/深对象膨胀。
// SAX 的单个词法字符串仍由 wire 上限约束；其临时增长空间包含在任务预算内。
struct ParseBounds final : nlohmann::json_sax<Json> {
    std::size_t nodes{}, strings{};
    unsigned depth{};
    void node() {
        if (++nodes > kNodes)
            throw http::CapacityError("avatar JSON node limit exceeded");
    }
    bool null() override {
        node();
        return true;
    }
    bool boolean(bool) override {
        node();
        return true;
    }
    bool number_integer(number_integer_t) override {
        node();
        return true;
    }
    bool number_unsigned(number_unsigned_t) override {
        node();
        return true;
    }
    bool number_float(number_float_t, const string_t&) override {
        node();
        return true;
    }
    bool string(string_t& value) override {
        node();
        if (value.size() > kMaximumImageUriCharacters || value.size() > kMaximumAvatarResponseBytes - strings)
            throw http::CapacityError("avatar JSON string limit exceeded");
        strings += value.size();
        return true;
    }
    bool binary(binary_t&) override {
        throw std::invalid_argument("binary avatar JSON unsupported");
    }
    bool start_object(std::size_t) override {
        node();
        if (++depth > kDepth)
            throw http::CapacityError("avatar JSON depth limit exceeded");
        return true;
    }
    bool key(string_t& value) override {
        node();
        if (value.size() > kKeyBytes)
            throw http::CapacityError("avatar JSON key limit exceeded");
        return true;
    }
    bool end_object() override {
        --depth;
        return true;
    }
    bool start_array(std::size_t count) override {
        return start_object(count);
    }
    bool end_array() override {
        return end_object();
    }
    bool parse_error(std::size_t, const std::string&, const nlohmann::detail::exception&) override {
        return false;
    }
};

inline Json parse(std::string_view bytes) {
    if (bytes.size() > kMaximumAvatarResponseBytes)
        throw http::CapacityError("avatar document byte limit exceeded");
    {
        ParseBounds bounds;
        if (!Json::sax_parse(bytes.begin(), bytes.end(), &bounds))
            throw std::runtime_error("invalid avatar JSON");
    }
    auto body = Json::parse(bytes.begin(), bytes.end(), [](int, Json::parse_event_t, Json& value) {
        if (value.is_string()) {
            auto& text = value.get_ref<std::string&>();
            // 词法缓冲可曾装过大图片；移入短字段前去掉多余容量，合法最大图片仍可通过。
            std::string compact(text.data(), text.size());
            text.swap(compact);
        }
        return true;
    });
    json_bytes(body);
    return body;
}

inline Json checked(http::Response response) {
    if (response.status >= 200 && response.status < 300)
        return parse(response.bytes);
    Json body;
    try {
        body = parse(response.bytes);
    } catch (const http::CapacityError&) {
        throw;
    } catch (const std::runtime_error&) {
        body = {{"detail", std::move(response.bytes)}};
    }
    throw ProtocolError(response.status, std::move(body));
}

inline AvatarSnapshot avatar_snapshot(Json&& body) {
    check_document(body);
    return {std::move(body.at("revision").get_ref<std::string&>()),
            std::move(body.at("user")),
            std::move(body.at("agent")),
            false};
}

struct DecodedAvatar {
    AvatarSnapshot snapshot;
    std::optional<std::string> sync_token;
};

inline DecodedAvatar decode(Json body) {
    DecodedAvatar result{avatar_snapshot(std::move(body)), std::nullopt};
    if (body.contains("sync_token"))
        result.sync_token = std::move(body.at("sync_token").get_ref<std::string&>());
    return result;
}
} // namespace agentluo::avatars_detail
