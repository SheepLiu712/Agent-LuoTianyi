#pragma once
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <cstdint>
#include <future>
#include <string>
#include <vector>

namespace agentluo {
struct DynamicPost {
    std::string id, content;
    double timestamp{};
    Json data = Json::object();
};

struct DynamicComment {
    std::string id, dynamic_id, content;
    double timestamp{};
    Json data = Json::object();
};

struct DynamicsUnreadStatus {
    bool has_unread{false};
    std::int64_t unread_count{};
    std::string latest_id;
};

struct DynamicsUnreadEvent {
    static constexpr const char* kEventId = "agentluo.dynamics_unread.v1";
    DynamicsUnreadStatus status;
};

class IDynamicsService {
  public:
    static constexpr const char* kServiceId = "agentluo.dynamics.v1";
    virtual ~IDynamicsService() = default;
    // JSON 分页为调用者保留 has_more / next_cursor。
    virtual std::future<Json> list_dynamics(std::size_t limit = 20, std::string cursor = {}) = 0;
    virtual std::future<DynamicPost> create_dynamic(std::string content) = 0;
    virtual std::future<Json> list_comments(std::string id, std::size_t limit = 20, std::string cursor = {}) = 0;
    virtual std::future<DynamicComment>
    create_comment(std::string id, std::string content, std::string parent_comment_id = {}) = 0;
    virtual std::future<DynamicsUnreadStatus> get_unread() = 0;
    virtual std::future<void> mark_read(Json cursor = Json::object()) = 0;
};
}
