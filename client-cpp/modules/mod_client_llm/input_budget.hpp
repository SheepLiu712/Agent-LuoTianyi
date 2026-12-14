#pragma once

#include <agentluo/support/json_budget.hpp>
#include <cstddef>
#include <ostream>
#include <stdexcept>
#include <streambuf>
#include <string>
#include <string_view>

namespace agentluo::client_llm_detail {
inline constexpr std::size_t kMaximumRequestBytes = 4 * 1024 * 1024;
inline constexpr std::size_t kMaximumImageBytes = 2 * 1024 * 1024;
inline constexpr std::size_t kMaximumMessageNodes = 8192;
inline constexpr std::size_t kMaximumInputWorkingSet = 32 * 1024 * 1024;

// Count JSON escaping without retaining a second, potentially much larger, string.
class InputCounter final : public std::streambuf {
    std::size_t bytes_{};

    std::streamsize xsputn(const char*, std::streamsize count) override {
        if (count < 0 || static_cast<std::size_t>(count) > kMaximumRequestBytes - bytes_)
            throw std::length_error("request JSON byte limit exceeded");
        bytes_ += static_cast<std::size_t>(count);
        return count;
    }
    int_type overflow(int_type value) override {
        if (!traits_type::eq_int_type(value, traits_type::eof()))
            xsputn(nullptr, 1);
        return traits_type::not_eof(value);
    }

  public:
    std::size_t count(const Json& payload) {
        std::ostream stream(this);
        stream.exceptions(std::ios::badbit | std::ios::failbit);
        stream << payload;
        return bytes_;
    }
};

inline void charge_images(const Json& node, std::size_t& remaining, bool image_field = false) {
    if (image_field && !node.is_string())
        throw std::invalid_argument("image_base64 must be a string");
    if (node.is_structured()) {
        for (auto it = node.begin(); it != node.end(); ++it)
            charge_images(it.value(), remaining, node.is_object() && it.key() == "image_base64");
    } else if (node.is_string()) {
        std::string_view text = node.get_ref<const std::string&>();
        if (text.starts_with("data:image/")) {
            const auto comma = text.find(',');
            if (comma != text.npos && text.substr(0, comma).ends_with(";base64")) {
                text.remove_prefix(comma + 1);
                image_field = true;
            }
        }
        if (image_field) {
            if (text.size() > remaining)
                throw std::length_error("image Base64 byte limit exceeded");
            remaining -= text.size();
        }
    }
}

inline std::size_t input_working_set(const Json& payload) {
    constexpr JsonBudget budget{.max_depth = 32, .max_nodes = 32768, .node_bytes = 128};
    const auto retained = estimate_json_bytes(payload, kMaximumRequestBytes, budget);
    if (retained > kMaximumRequestBytes)
        throw std::length_error("request JSON allocation, depth or node limit exceeded");
    if (const auto messages = payload.find("messages"); messages != payload.end()) {
        if (!messages->is_array())
            throw std::invalid_argument("messages must be an array");
        if (estimate_json_bytes(*messages, kMaximumRequestBytes, {.max_nodes = kMaximumMessageNodes}) >
            kMaximumRequestBytes)
            throw std::length_error("message node limit exceeded");
    }
    auto image_bytes = kMaximumImageBytes;
    charge_images(payload, image_bytes);
    // Request copy, provider tree and serialization (including string growth and generated fields).
    return 2 * retained + 2 * InputCounter{}.count(payload) + 4096;
}
} // namespace agentluo::client_llm_detail
