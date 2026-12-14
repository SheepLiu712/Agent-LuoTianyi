#pragma once
#include <agentluo/support/json_budget.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <stdexcept>
#include <string>
#include <utility>
#include <ostream>
#include <streambuf>

namespace agentluo::local_ipc_detail {
constexpr std::size_t kMaxRpcIdBytes = 128;
constexpr std::size_t kMaxRpcResultBytes = 64 * 1024;
constexpr std::size_t kMaxRpcNodes = 4096;
constexpr int kMaxRpcDepth = 32;

inline bool valid_rpc_id(const agentluo::Json& id) {
    return id.is_null() || id.is_number() ||
           (id.is_string() && id.get_ref<const std::string&>().size() <= kMaxRpcIdBytes);
}

inline std::size_t rpc_json_bytes(const Json& value, std::size_t limit) {
    return estimate_json_bytes(value, limit, {.max_depth = kMaxRpcDepth, .max_nodes = kMaxRpcNodes, .node_bytes = 128});
}

inline agentluo::Json parse_rpc(const std::string& text) {
    std::size_t nodes = 0;
    return agentluo::Json::parse(text, [&](int depth, agentluo::Json::parse_event_t, agentluo::Json&) {
        if (depth > kMaxRpcDepth || ++nodes > kMaxRpcNodes)
            throw std::length_error("IPC request structure limit");
        return true;
    });
}

class RpcOutputBuffer final : public std::streambuf {
    std::string bytes_;
    std::size_t limit_;

    std::streamsize xsputn(const char* bytes, std::streamsize count) override {
        if (count < 0 || static_cast<std::size_t>(count) > limit_ - bytes_.size())
            throw std::length_error("IPC response byte limit");
        bytes_.append(bytes, static_cast<std::size_t>(count));
        return count;
    }
    int_type overflow(int_type character) override {
        if (traits_type::eq_int_type(character, traits_type::eof()))
            return traits_type::not_eof(character);
        const char byte = traits_type::to_char_type(character);
        xsputn(&byte, 1);
        return character;
    }

  public:
    explicit RpcOutputBuffer(std::size_t limit) : limit_(limit) {
    }
    std::string take() {
        return std::move(bytes_);
    }
};

inline std::string rpc_wire(const agentluo::Json& value, std::size_t limit) {
    RpcOutputBuffer buffer(limit);
    std::ostream stream(&buffer);
    stream.exceptions(std::ios::badbit | std::ios::failbit);
    stream << value;
    return buffer.take();
}
} // namespace agentluo::local_ipc_detail
