#pragma once
#include <agentluo/contracts/json.hpp>
#include <future>
#include <string>

namespace agentluo {
struct AvatarSnapshot {
    std::string revision;
    Json user = nullptr, agent = nullptr;
    bool not_modified{false};
};

struct AvatarsUpdatedEvent {
    static constexpr const char* kEventId = "agentluo.avatars_updated.v1";
    AvatarSnapshot avatars;
};

class IAvatarService {
  public:
    static constexpr const char* kServiceId = "agentluo.avatars.v1";
    virtual ~IAvatarService() = default;
    virtual std::future<AvatarSnapshot> sync_avatars(bool force = false) = 0;
    virtual std::future<AvatarSnapshot> upload_avatar(std::string side, Json data_uri_or_null) = 0;
};
}
