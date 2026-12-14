// Private authentication admission limits. All sizes are bytes, including UTF-8 input.
#pragma once
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <future>
#include <stdexcept>
#include <string>
#include <utility>
#include <agentluo/support/async_service.hpp>
#include <memory>
#include <mutex>
#include <type_traits>
#include <ostream>
#include <streambuf>

namespace agentluo::auth_detail::capacity {
inline constexpr std::size_t kUrlBytes = 8 * 1024;
inline constexpr std::size_t kUsernameBytes = 256;
inline constexpr std::size_t kPasswordBytes = 1024;
inline constexpr std::size_t kTokenBytes = 8 * 1024;
inline constexpr std::size_t kJsonDumpBytes = 64 * 1024;
inline constexpr std::size_t kRequestBytes = 128 * 1024;
inline constexpr std::size_t kRequestPoolBytes = 1024 * 1024;
// One serial worker: response bytes/DOM, serialization and agreement content.
// This allowance is shared once by the worker, rather than reserved per queued task.
inline constexpr std::size_t kResponseWorkingBytes = 2 * 1024 * 1024;
inline constexpr std::size_t kInFlightBytes = kRequestPoolBytes + kResponseWorkingBytes;
// A 64 KiB HTTP body dump, ciphertext/password copies and URL construction.
// HTTP receive buffers already have their own shared transport limits.
inline constexpr std::size_t kWorkingBytes = kJsonDumpBytes + 16 * 1024;
inline constexpr std::size_t kResultDumpBytes = 256 * 1024;
inline constexpr std::size_t kResultRetainedBytes = 512 * 1024;

inline std::size_t add(std::size_t left, std::size_t right, std::size_t limit = kRequestBytes) {
    if (left > limit || right > limit - left)
        throw std::length_error("auth retained capacity exceeds " + std::to_string(limit) + " bytes");
    return left + right;
}
inline std::size_t string_bytes(const std::string& value, std::size_t limit) {
    if (value.size() > limit)
        throw std::length_error("auth string field exceeds " + std::to_string(limit) + " bytes");
    // Include the terminator even for a short string, conservatively counting SSO twice.
    return add(sizeof(std::string), add(value.capacity(), 1));
}

// Inspect by reference before dump(), get<string>() or any other copying operation.
// Map node links/alignment and allocation bookkeeping receive a conservative allowance.
inline std::size_t json_bytes(const Json& value, std::size_t limit = kRequestBytes,
                              std::size_t string_limit = 8 * 1024,
                              unsigned depth_limit = 8, std::size_t node_limit = 256) {
    std::size_t nodes = 0;
    const auto sum = [limit](std::size_t left, std::size_t right) { return add(left, right, limit); };
    const auto string_size = [&](const std::string& text, std::size_t max_size) {
        if (text.size() > max_size)
            throw std::length_error("auth JSON string exceeds " + std::to_string(max_size) + " bytes");
        return sum(sizeof(std::string), sum(text.capacity(), 1));
    };
    const auto visit = [&](const auto& self, const Json& node, unsigned depth) -> std::size_t {
        if (depth > depth_limit || ++nodes > node_limit)
            throw std::length_error("auth JSON depth/node limit exceeded");
        std::size_t bytes = sizeof(Json);
        if (node.is_string())
            return sum(bytes, string_size(node.get_ref<const std::string&>(), string_limit));
        if (node.is_array()) {
            const auto& array = node.get_ref<const Json::array_t&>();
            if (array.capacity() > limit / sizeof(Json))
                throw std::length_error("auth JSON array retained byte limit exceeded");
            bytes = sum(bytes, sum(sizeof(Json::array_t), array.capacity() * sizeof(Json)));
            for (const auto& item : array)
                bytes = sum(bytes, self(self, item, depth + 1));
        } else if (node.is_object()) {
            if (node.size() > 64)
                throw std::length_error("auth JSON object exceeds 64 fields");
            bytes = sum(bytes, sizeof(Json::object_t));
            for (auto item = node.begin(); item != node.end(); ++item) {
                bytes = sum(bytes, string_size(item.key(), 128));
                bytes = sum(bytes, sizeof(Json::object_t::value_type) + 4 * sizeof(void*) + 32);
                bytes = sum(bytes, self(self, item.value(), depth + 1));
            }
        } else if (node.is_binary() || node.is_discarded()) {
            throw std::invalid_argument("auth JSON value must be standard JSON");
        }
        return bytes;
    };
    return visit(visit, value, 0);
}

// Count serialization without allocating a dump string. The serializer writes
// escaped strings in bounded chunks, so even escaping-heavy input stops early.
class DumpCounter final : public std::streambuf {
    std::size_t bytes_{};
    std::size_t limit_;
    std::streamsize xsputn(const char*, std::streamsize size) override {
        bytes_ = add(bytes_, static_cast<std::size_t>(size), limit_);
        return size;
    }
    int_type overflow(int_type value) override {
        if (!traits_type::eq_int_type(value, traits_type::eof()))
            bytes_ = add(bytes_, 1, limit_);
        return traits_type::not_eof(value);
    }
  public:
    explicit DumpCounter(std::size_t limit) : limit_(limit) {
    }
};
inline void dump_limit(const Json& value, std::size_t limit) {
    DumpCounter counter(limit);
    std::ostream output(&counter);
    output.exceptions(std::ios::badbit | std::ios::failbit);
    output << value;
}
inline void validate_result(const Json& value) {
    json_bytes(value, kResultRetainedBytes, kResultDumpBytes, 16, 2048);
    dump_limit(value, kResultDumpBytes);
}
inline Json parse_result(const std::string& text) {
    if (text.size() > kResultDumpBytes)
        throw std::length_error("auth response body exceeds 262144 bytes");
    // Stop adversarial tiny-node/deep documents while parsing, before a large DOM
    // is built. A node allowance includes container growth and map allocation.
    std::size_t retained = 0;
    auto callback = [&](int depth, Json::parse_event_t event, Json& value) {
        if (depth > 16)
            throw std::length_error("auth response JSON exceeds 16 levels");
        if (event == Json::parse_event_t::object_start || event == Json::parse_event_t::array_start ||
            event == Json::parse_event_t::key || event == Json::parse_event_t::value) {
            retained = add(retained, 256, kResultRetainedBytes);
            if (value.is_string()) {
                const auto& string = value.get_ref<const std::string&>();
                retained = add(retained, add(string.capacity(), 1, kResultRetainedBytes), kResultRetainedBytes);
            }
        }
        return true;
    };
    Json result;
    try {
        result = Json::parse(text, callback);
    } catch (const Json::parse_error&) {
        result = Json{{"detail", text}};
    }
    validate_result(result);
    return result;
}

inline void field(const Json& body, const char* key, std::size_t limit, bool required = false) {
    const auto found = body.find(key);
    if (found == body.end()) {
        if (required)
            throw std::invalid_argument("auth required string field missing");
        return;
    }
    if (!found->is_string())
        throw std::invalid_argument("auth field must be a string");
    string_bytes(found->get_ref<const std::string&>(), limit);
}
enum class BodyKind {
    Register,
    Reset,
    Acceptance
};
inline std::size_t validate_body(const Json& body, BodyKind kind) {
    if (!body.is_object())
        throw std::invalid_argument("auth request must be an object");
    field(body, "username", kUsernameBytes);
    field(body, "new_username", kUsernameBytes);
    field(body, "invite_code", 1024);
    field(body, "agreement_version", 256);
    field(body, "password", kPasswordBytes);
    field(body, "new_password", kPasswordBytes);
    if (body.contains("accepted") && !body.at("accepted").is_boolean())
        throw std::invalid_argument("auth accepted field must be boolean");
    if (kind == BodyKind::Register)
        field(body, "password", kPasswordBytes, true);
    else if (kind == BodyKind::Reset)
        field(body, "new_password", kPasswordBytes, true);
    else if (body.contains("credential")) {
        const auto credential = body.find("credential");
        if (!credential->is_object())
            throw std::invalid_argument("auth credential must be an object");
        field(*credential, "kind", 32, true);
        field(*credential, "username", kUsernameBytes);
        const auto& name = credential->at("kind").get_ref<const std::string&>();
        if (name == "password")
            field(*credential, "password", kPasswordBytes, true);
        else if (name == "auto_login")
            field(*credential, "token", kTokenBytes, true);
        else
            throw std::invalid_argument("invalid agreement credential kind");
    }
    const auto retained = json_bytes(body);
    dump_limit(body, kJsonDumpBytes);
    return retained;
}

// ServiceExecutor accounts only its queue. This independent lease remains charged
// through execution; moving the function out also frees captured input before a
// caller destroys the completed future's packaged_task state.
class Executor {
    struct State {
        std::mutex mutex;
        // Keep one shared response workspace reserved for the serial worker.
        std::size_t used{kResponseWorkingBytes};
    };
    struct Lease {
        std::shared_ptr<State> state;
        std::size_t bytes;
        bool active{};
        Lease(std::shared_ptr<State> owner, std::size_t size) : state(std::move(owner)), bytes(size) {
        }
        ~Lease() {
            if (active) {
                std::lock_guard lock(state->mutex);
                state->used -= bytes;
            }
        }
    };
    std::shared_ptr<State> state_ = std::make_shared<State>();
    ServiceExecutor executor_;

  public:
    void stop(bool cancel_pending = false) {
        executor_.stop(cancel_pending);
    }
    std::size_t retained_bytes() const {
        std::lock_guard lock(state_->mutex);
        // Task leases only; the fixed worker workspace is reserved separately.
        return state_->used - kResponseWorkingBytes;
    }
    template <class F> auto submit(F fn, std::size_t payload = 0) -> std::future<std::invoke_result_t<F>> {
        using Result = std::invoke_result_t<F>;
        if (payload > kRequestBytes)
            throw std::length_error("auth request exceeds 131072 retained bytes");
        const auto captured = add(payload, sizeof(F), kInFlightBytes);
        const auto bytes = add(captured, kWorkingBytes + ServiceExecutor::kEstimatedTaskOverheadBytes,
                               kInFlightBytes);
        std::shared_ptr<Lease> lease;
        {
            std::lock_guard lock(state_->mutex);
            if (bytes > kInFlightBytes - state_->used)
                throw std::length_error("auth request pool exceeds 1048576 bytes (3145728 including response workspace)");
            // Allocate before charging so allocation failure cannot leak a reservation.
            lease = std::make_shared<Lease>(state_, bytes);
            state_->used += bytes;
            lease->active = true;
        }
        return executor_.submit([fn = std::move(fn), lease = std::move(lease)]() mutable -> Result {
            auto active_lease = std::move(lease);
            auto active_fn = std::move(fn);
            return active_fn();
        }, captured);
    }
};
} // namespace agentluo::auth_detail::capacity
