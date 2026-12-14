#pragma once
#include <agentluo/contracts/json.hpp>
#include <future>

namespace agentluo {
struct PreferencesUpdatedEvent {
    static constexpr const char* kEventId = "agentluo.preferences_updated.v1";
    Json preferences = Json::object();
};

class IPreferencesService {
  public:
    static constexpr const char* kServiceId = "agentluo.preferences.v1";
    virtual ~IPreferencesService() = default;
    virtual std::future<Json> fetch_preferences() = 0;
    virtual std::future<void> overwrite_preferences(const Json& preferences, bool force = false) = 0;
};
}
