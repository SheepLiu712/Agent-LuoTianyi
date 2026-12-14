/** Bounded, SDK-independent JSON loading and stable alias storage. */
#pragma once
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <cstdint>
#include <stdexcept>
#include <string>
#include "asset_budget.hpp"
#include <algorithm>
#include <filesystem>
#include <fstream>
#include <map>

namespace agentluo::live2d_detail {
// SAX first: no DOM and no throwing user callbacks during DOM construction.
// Account for map nodes, vector growth, strings, and allocation overhead before
// Json::parse allocates the resident tree. Scratch is reserved before file read.
class AssetJsonScan final : public nlohmann::json_sax<Json> {
    std::size_t depth_{}, events_{};
    bool event() {
        bytes += 256;
        return ++events_ <= 8192;
    }
    bool text(const std::string& value) {
        bytes += 64 + 2 * value.capacity();
        return event();
    }
  public:
    std::uint64_t bytes{};
    bool null() override {
        return event();
    }
    bool boolean(bool) override {
        return event();
    }
    bool number_integer(Json::number_integer_t) override {
        return event();
    }
    bool number_unsigned(Json::number_unsigned_t) override {
        return event();
    }
    bool number_float(Json::number_float_t, const Json::string_t&) override {
        return event();
    }
    bool string(Json::string_t& value) override {
        return text(value);
    }
    bool binary(Json::binary_t&) override {
        return false;
    }
    bool start_object(std::size_t) override {
        return ++depth_ <= 32 && event();
    }
    bool key(Json::string_t& value) override {
        return text(value);
    }
    bool end_object() override {
        --depth_;
        return event();
    }
    bool start_array(std::size_t) override {
        return ++depth_ <= 32 && event();
    }
    bool end_array() override {
        --depth_;
        return event();
    }
    bool parse_error(std::size_t, const std::string&, const Json::exception&) override {
        return false;
    }
};
inline Json read_asset_json(const std::filesystem::path& path, AssetBudget& budget) {
    std::ifstream stream(path, std::ios::binary | std::ios::ate);
    if (!stream)
        throw std::runtime_error("cannot open " + path.string());
    const auto size = stream.tellg();
    if (size <= 0 || size > AssetLimits::kJsonFileBytes)
        throw AssetBudgetError("JSON file (maximum 262144 bytes)", size > 0 ? static_cast<std::uint64_t>(size) : 0,
                               std::min<std::uint64_t>(budget.remaining_bytes(), AssetLimits::kJsonFileBytes));
    auto scratch = budget.reserve(6 * static_cast<std::uint64_t>(size) + 64 * 1024, "JSON read/parser scratch");
    stream.seekg(0);
    std::string bytes(static_cast<std::size_t>(size), '\0');
    if (!stream.read(bytes.data(), static_cast<std::streamsize>(bytes.size())) ||
        stream.peek() != std::char_traits<char>::eof())
        throw std::runtime_error("Cubism JSON changed during read");
    AssetJsonScan scan;
    if (!Json::sax_parse(bytes, &scan))
        throw std::runtime_error("invalid Cubism JSON or structural limit exceeded (depth 32 / 8192 events)");
    auto resident = budget.reserve(scan.bytes, "JSON tree");
    auto result = Json::parse(bytes); // no callbacks that could throw while partially building a DOM
    resident.retain();
    return result;
}
// For existing configuration JSON, charge before making the renderer's copy.
inline std::uint64_t asset_json_copy_bytes(const Json& value, int depth = 0) {
    if (depth > 32)
        throw std::invalid_argument("Cubism configuration JSON exceeds depth 32");
    std::uint64_t bytes = 256;
    if (value.is_string())
        bytes += 64 + 2 * value.get_ref<const std::string&>().capacity();
    else if (value.is_structured())
        for (auto it = value.begin(); it != value.end(); ++it) {
            if (value.is_object())
                bytes += AssetBudget::entry_bytes(it.key().size());
            bytes += asset_json_copy_bytes(it.value(), depth + 1);
            if (bytes > AssetLimits::kCeilingBytes)
                throw AssetBudgetError("configuration JSON", bytes, AssetLimits::kCeilingBytes);
        }
    return bytes;
}
class JsonAssets {
    std::map<std::string, Json, std::less<>> files_;
    std::map<std::string, const Json*, std::less<>> aliases_;
  public:
    JsonAssets() = default;
    JsonAssets(const JsonAssets&) = delete;
    JsonAssets& operator=(const JsonAssets&) = delete;
    JsonAssets(JsonAssets&&) = delete;
    JsonAssets& operator=(JsonAssets&&) = delete;
    const Json& load(const std::filesystem::path& path, AssetBudget& budget) {
        const auto key = path.lexically_normal().generic_string();
        if (const auto found = files_.find(key); found != files_.end())
            return found->second;
        auto metadata = budget.reserve(AssetBudget::entry_bytes(key.size()), "JSON file metadata");
        // Allocate the map node/key before loading. If parsing fails, remove
        // the placeholder; no retained tree charge can leak on emplace failure.
        const auto found = files_.try_emplace(key).first;
        try {
            found->second = read_asset_json(path, budget);
        } catch (...) {
            files_.erase(found);
            throw;
        }
        metadata.retain();
        return found->second;
    }
    void alias(std::string_view name, const Json& value, AssetBudget& budget) {
        if (const auto found = aliases_.find(name); found != aliases_.end()) {
            found->second = &value;
            return;
        }
        auto metadata = budget.reserve(AssetBudget::entry_bytes(name.size()), "JSON alias metadata");
        aliases_.emplace(std::string(name), &value);
        metadata.retain();
    }
    const Json* find(std::string_view name) const {
        const auto found = aliases_.find(name);
        return found == aliases_.end() ? nullptr : found->second;
    }
};
} // namespace agentluo::live2d_detail
