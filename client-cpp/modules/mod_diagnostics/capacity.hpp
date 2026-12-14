// Private diagnostics budgets; byte limits include retained capacity, not only size().
#pragma once
#include <stdexcept>
#include <agentluo/contracts/diagnostics.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <future>
#include <string>
#include <utility>
#include <vector>
#include "command_parser.hpp"
#include <agentluo/support/async_service.hpp>
#include <agentluo/support/byte_budget.hpp>
#include <type_traits>
#include <ostream>
#include <streambuf>

namespace agentluo::diagnostics_detail::capacity {
inline constexpr std::size_t kUrlBytes = 8 * 1024;
inline constexpr std::size_t kPathBytes = 4 * 1024;
inline constexpr std::size_t kScriptTextBytes = 1024 * 1024;
inline constexpr std::size_t kScriptRetainedBytes = 2 * 1024 * 1024;
inline constexpr std::size_t kCommandResultBytes = 256 * 1024;
inline constexpr std::size_t kScriptResultBytes = 1024 * 1024;
inline constexpr std::size_t kInFlightBytes = 4 * 1024 * 1024;
inline constexpr std::size_t kWorkingBytes = kCommandResultBytes + 2 * kMaxCommandBytes;

inline std::size_t add(std::size_t left, std::size_t right, std::size_t limit) {
    if (left > limit || right > limit - left)
        throw std::length_error("diagnostics retained capacity exceeds " + std::to_string(limit) + " bytes");
    return left + right;
}
inline std::size_t string_bytes(const std::string& value, std::size_t limit,
                                std::size_t retained_limit = kScriptRetainedBytes) {
    if (value.size() > limit)
        throw std::length_error("diagnostics input field exceeds " + std::to_string(limit) + " bytes");
    return add(sizeof(std::string), add(value.capacity(), 1, retained_limit), retained_limit);
}
inline std::size_t script_bytes(const std::vector<std::string>& lines) {
    if (lines.size() > kMaxScriptCommands)
        throw std::length_error("script exceeds 1024 commands");
    if (lines.capacity() > kScriptRetainedBytes / sizeof(std::string))
        throw std::length_error("script vector capacity exceeds 2097152 bytes");
    auto retained = add(sizeof(lines), lines.capacity() * sizeof(std::string), kScriptRetainedBytes);
    std::size_t text = 0;
    for (const auto& line : lines) {
        text = add(text, line.size(), kScriptTextBytes);
        retained = add(retained, string_bytes(line, kMaxCommandBytes), kScriptRetainedBytes);
    }
    return retained;
}

inline std::size_t json_bytes(const Json& value) {
    std::size_t nodes = 0;
    const auto visit = [&](const auto& self, const Json& node, unsigned depth) -> std::size_t {
        if (depth > 16 || ++nodes > 8192)
            throw std::length_error("diagnostics result JSON depth/node limit exceeded");
        auto bytes = sizeof(Json);
        if (node.is_string())
            return add(bytes, string_bytes(node.get_ref<const std::string&>(), kCommandResultBytes,
                                            kCommandResultBytes), kCommandResultBytes);
        if (node.is_array()) {
            const auto& array = node.get_ref<const Json::array_t&>();
            if (array.capacity() > kCommandResultBytes / sizeof(Json))
                throw std::length_error("diagnostics result JSON array capacity exceeded");
            bytes = add(bytes, sizeof(Json::array_t) + array.capacity() * sizeof(Json), kCommandResultBytes);
            for (const auto& item : array)
                bytes = add(bytes, self(self, item, depth + 1), kCommandResultBytes);
        } else if (node.is_object()) {
            bytes = add(bytes, sizeof(Json::object_t), kCommandResultBytes);
            for (auto item = node.begin(); item != node.end(); ++item) {
                bytes = add(bytes, string_bytes(item.key(), kCommandResultBytes, kCommandResultBytes),
                            kCommandResultBytes);
                bytes = add(bytes, sizeof(Json::object_t::value_type) + 4 * sizeof(void*) + 32,
                            kCommandResultBytes);
                bytes = add(bytes, self(self, item.value(), depth + 1), kCommandResultBytes);
            }
        } else if (node.is_binary() || node.is_discarded()) {
            throw std::length_error("diagnostics result requires standard JSON");
        }
        return bytes;
    };
    return visit(visit, value, 0);
}
inline std::size_t result_bytes(const CommandResult& result) {
    return add(add(sizeof(CommandResult),
                   string_bytes(result.output, kCommandResultBytes, kCommandResultBytes), kCommandResultBytes),
               json_bytes(result.data), kCommandResultBytes);
}
class DumpCounter final : public std::streambuf {
    std::size_t limit_;
    std::streamsize xsputn(const char*, std::streamsize size) override {
        bytes = add(bytes, static_cast<std::size_t>(size), limit_);
        return size;
    }
    int_type overflow(int_type value) override {
        if (!traits_type::eq_int_type(value, traits_type::eof()))
            bytes = add(bytes, 1, limit_);
        return traits_type::not_eof(value);
    }
  public:
    std::size_t bytes{};
    explicit DumpCounter(std::size_t limit) : limit_(limit) {
    }
};
class DumpBuffer final : public std::streambuf {
  public:
    explicit DumpBuffer(std::string& output) {
        setp(output.data(), output.data() + output.size());
    }
};
inline CommandResult from_json(bool ok, Json data) {
    // Bound JSON before constructing the serialized string or copying a second tree.
    const auto retained = add(sizeof(CommandResult) + sizeof(std::string) + 1,
                              json_bytes(data), kCommandResultBytes);
    DumpCounter counter(kCommandResultBytes - retained);
    std::ostream count(&counter);
    count.exceptions(std::ios::badbit | std::ios::failbit);
    count << data;
    std::string output(counter.bytes, '\0');
    // Check the implementation's actual capacity before serializing into it.
    add(retained, output.capacity(), kCommandResultBytes);
    DumpBuffer buffer(output);
    std::ostream stream(&buffer);
    stream.exceptions(std::ios::badbit | std::ios::failbit);
    stream << data;
    CommandResult result{ok, std::move(output), std::move(data)};
    result_bytes(result);
    return result;
}
inline std::string error_text(const char* text) {
    std::size_t size = 0;
    while (size <= 4096 && text[size])
        ++size;
    if (size > 4096)
        return "diagnostics error exceeds 4096 bytes";
    return std::string(text, size);
}

class Executor {
    ByteBudget budget_{kInFlightBytes};
    ServiceExecutor executor_;

  public:
    void stop(bool cancel_pending = false) {
        executor_.stop(cancel_pending);
    }
    std::size_t retained_bytes() const {
        return budget_.used();
    }
    template <class F>
    auto submit(F fn, std::size_t payload, std::size_t result_reserve = 0)
        -> std::future<std::invoke_result_t<F>> {
        using Result = std::invoke_result_t<F>;
        const auto captured = add(payload, sizeof(F), kInFlightBytes);
        const auto bytes = add(add(captured, result_reserve, kInFlightBytes),
                               kWorkingBytes + ServiceExecutor::kEstimatedTaskOverheadBytes, kInFlightBytes);
        auto lease = budget_.acquire(bytes);
        return executor_.submit([fn = std::move(fn), lease = std::move(lease)]() mutable -> Result {
            auto active_lease = std::move(lease);
            auto active_fn = std::move(fn);
            return active_fn();
        }, captured);
    }
};
} // namespace agentluo::diagnostics_detail::capacity
