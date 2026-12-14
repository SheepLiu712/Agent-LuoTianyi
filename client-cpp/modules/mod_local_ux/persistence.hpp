#pragma once
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <stdexcept>
#include <string>
#include "validation.hpp"
#include <agentluo/support/bounded_json_writer.hpp>
#include <array>
#include <fstream>

namespace agentluo::local_ux_detail {
inline void persist(const std::filesystem::path& path, const Json& data) {
    check_saved(data);
    write_bounded_json(path, data, kMaximumFileBytes);
}

inline Json read_saved(const std::filesystem::path& path) {
    std::ifstream input(path, std::ios::binary);
    if (!input)
        throw std::runtime_error("cannot read local UX file");
    std::string bytes;
    std::array<char, 4096> chunk{};
    while (input) {
        input.read(chunk.data(), chunk.size());
        const auto count = static_cast<std::size_t>(input.gcount());
        if (count > kMaximumFileBytes - bytes.size())
            throw std::length_error("local UX file byte limit");
        bytes.append(chunk.data(), count);
    }
    if (!input.eof())
        throw std::runtime_error("local UX file read failed");
    std::size_t nodes = 0;
    auto saved = Json::parse(bytes, [&](int depth, Json::parse_event_t, Json&) {
        if (depth > 8 || ++nodes > 2048)
            throw std::length_error("local UX file structure limit");
        return true;
    });
    check_saved(saved);
    return saved;
}
} // 命名空间 agentluo::local_ux_detail
