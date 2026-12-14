#pragma once

#include <cstddef>
#include <utility>
#include <stdexcept>
#include <string>

namespace agentluo::diagnostics_detail {
constexpr std::size_t kMaxCommandBytes = 65536;
constexpr std::size_t kMaxScriptCommands = 1024;

struct ParsedCommand {
    std::string name_;
    std::string argument_;
};

inline ParsedCommand parse_command(std::string line) {
    if (line.size() > kMaxCommandBytes)
        throw std::length_error("command too long");
    const auto first = line.find_first_not_of(" \t\r\n");
    if (first == line.npos)
        throw std::invalid_argument("empty command");
    line.erase(0, first);
    const auto split = line.find_first_of(" \t\r\n");
    auto name = line.substr(0, split);
    std::string argument = split == line.npos ? "" : line.substr(split);
    const auto argument_start = argument.find_first_not_of(" \t\r\n");
    argument = argument_start == argument.npos ? "" : argument.substr(argument_start);
    const auto end = argument.find_last_not_of(" \t\r\n");
    if (end != argument.npos)
        argument.erase(end + 1);
    return {std::move(name), std::move(argument)};
}
} // namespace agentluo::diagnostics_detail
