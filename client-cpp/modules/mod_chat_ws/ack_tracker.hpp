#pragma once
#include <agentluo/contracts/json.hpp>
#include <map>
#include <mutex>
#include <optional>

namespace agentluo::chat::detail {
class AckRegistration;
class AckTracker {
    friend class AckRegistration;
    struct Entry {
        std::uint64_t generation;
        std::optional<Json> reply;
        bool waiting_for_reply{};
    };
    std::map<std::string, Entry> entries_;

  public:
    // Called with the connection mutex held.
    bool accept(const std::string& id, std::uint64_t generation, const Json& reply);
};
class AckRegistration final {
    AckTracker& tracker_;
    std::mutex& mutex_;
    std::map<std::string, AckTracker::Entry>::iterator entry_;

  public:
    AckRegistration(AckTracker&, std::mutex&, const std::string& id, std::uint64_t generation);
    AckRegistration(const AckRegistration&) = delete;
    AckRegistration& operator=(const AckRegistration&) = delete;
    ~AckRegistration();
    // Caller holds mutex_ while checking or consuming the reply.
    bool ready() const;
    void begin_attempt();
    std::optional<Json> take();
};
} // namespace agentluo::chat::detail
