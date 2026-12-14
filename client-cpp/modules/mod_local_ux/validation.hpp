#pragma once

#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <cstdint>
#include <stdexcept>
#include <string>
#include <vector>
#include <limits>

namespace agentluo::local_ux_detail {
inline constexpr std::size_t kMaximumPrompts = 12;
inline constexpr std::size_t kMaximumPromptCharacters = 60;
inline constexpr std::size_t kMaximumAccountBytes = 256;
inline constexpr std::size_t kMaximumAccounts = 32;
inline constexpr std::size_t kMaximumDraftBytes = 80 * 1024;
inline constexpr std::size_t kMaximumPathBytes = 4096;
inline constexpr std::size_t kMaximumAnchorBytes = 256;
inline constexpr std::size_t kMaximumStoredBytes = 256 * 1024;
inline constexpr std::size_t kMaximumFileBytes = 2 * 1024 * 1024;
inline constexpr std::uint64_t kBytesPerMib = 1024 * 1024;
inline constexpr std::uint64_t kMaximumQuotaMib = std::numeric_limits<std::uint64_t>::max() / kBytesPerMib;

struct Utf8Sequence {
    unsigned code_point_;
    unsigned continuation_bytes_;
    unsigned minimum_code_point_;
};

inline Utf8Sequence start_sequence(unsigned char character) {
    if (character >= 0xc2 && character <= 0xdf)
        return {character & 31U, 1, 0x80};
    if (character >= 0xe0 && character <= 0xef)
        return {character & 15U, 2, 0x800};
    if (character >= 0xf0 && character <= 0xf4)
        return {character & 7U, 3, 0x10000};
    throw std::invalid_argument("invalid UTF-8 prompt");
}

inline std::size_t characters(const std::string& text) {
    // 拒绝超长编码、代理码点及超出 U+10FFFF 的 UTF-8 输入。
    std::size_t count = 0;
    for (std::size_t position = 0; position < text.size(); ++count) {
        const auto character = static_cast<unsigned char>(text[position++]);
        if (character < 0x80)
            continue;
        auto sequence = start_sequence(character);
        while (sequence.continuation_bytes_--) {
            if (position == text.size())
                throw std::invalid_argument("truncated UTF-8 prompt");
            const auto continuation = static_cast<unsigned char>(text[position++]);
            if ((continuation & 0xc0) != 0x80)
                throw std::invalid_argument("invalid UTF-8 prompt");
            sequence.code_point_ = (sequence.code_point_ << 6) | (continuation & 63);
        }
        if (sequence.code_point_ < sequence.minimum_code_point_ || sequence.code_point_ > 0x10ffff ||
            (sequence.code_point_ >= 0xd800 && sequence.code_point_ <= 0xdfff))
            throw std::invalid_argument("invalid UTF-8 prompt");
    }
    return count;
}

inline void check_account(const std::string& account) {
    if (account.empty() || account.size() > kMaximumAccountBytes || account.capacity() > 2 * kMaximumAccountBytes)
        throw std::invalid_argument("account_key must contain 1..256 bytes");
}

inline void check_prompts(const std::vector<std::string>& prompts) {
    if (prompts.size() > kMaximumPrompts)
        throw std::length_error("at most 12 prompts");
    if (prompts.capacity() > 2 * kMaximumPrompts)
        throw std::length_error("prompt allocation limit");
    for (const auto& prompt : prompts) {
        if (prompt.size() > 4 * kMaximumPromptCharacters || prompt.capacity() > 8 * kMaximumPromptCharacters ||
            characters(prompt) > kMaximumPromptCharacters)
            throw std::length_error("prompt exceeds 60 UTF-8 characters");
    }
}

inline void check_saved(const Json& saved) {
    if (!saved.is_object() || saved.size() != 4 || !saved.at("drafts").is_object() ||
        !saved.at("anchors").is_object() || !saved.at("prompts").is_array())
        throw std::runtime_error("invalid local UX file");
    const auto& drafts = saved.at("drafts");
    const auto& anchors = saved.at("anchors");
    if (drafts.size() > kMaximumAccounts || anchors.size() > kMaximumAccounts)
        throw std::length_error("local UX account count limit");
    std::size_t accounts = drafts.size();
    std::size_t bytes = 0;
    for (auto entry = drafts.begin(); entry != drafts.end(); ++entry) {
        check_account(entry.key());
        if (!entry.value().is_object() || entry.value().size() != 2)
            throw std::invalid_argument("invalid draft fields");
        const auto& text = entry.value().at("text").get_ref<const std::string&>();
        const auto& image = entry.value().at("staged_image_path").get_ref<const std::string&>();
        if (text.size() > kMaximumDraftBytes || image.size() > kMaximumPathBytes)
            throw std::length_error("saved draft byte limit");
        bytes += entry.key().size() + text.size() + image.size();
    }
    for (auto entry = anchors.begin(); entry != anchors.end(); ++entry) {
        check_account(entry.key());
        const auto& anchor = entry.value().get_ref<const std::string&>();
        if (anchor.size() > kMaximumAnchorBytes)
            throw std::length_error("saved anchor byte limit");
        bytes += entry.key().size() + anchor.size();
        if (!drafts.contains(entry.key()))
            ++accounts;
    }
    const auto& prompts = saved.at("prompts");
    if (prompts.size() > kMaximumPrompts)
        throw std::runtime_error("invalid saved prompts");
    for (const auto& item : prompts) {
        const auto& prompt = item.get_ref<const std::string&>();
        if (prompt.size() > 4 * kMaximumPromptCharacters || characters(prompt) > kMaximumPromptCharacters)
            throw std::runtime_error("invalid saved prompt length");
        bytes += prompt.size();
    }
    if (accounts > kMaximumAccounts || bytes > kMaximumStoredBytes)
        throw std::length_error("local UX account or total byte limit");
    if (!saved.at("quota_mib").is_number_integer() || saved.at("quota_mib") < 0 ||
        saved.at("quota_mib").get<std::uint64_t>() > kMaximumQuotaMib)
        throw std::runtime_error("invalid saved quota");
}
} // 命名空间 agentluo::local_ux_detail
