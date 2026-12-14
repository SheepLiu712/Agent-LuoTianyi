#pragma once
#include "replay_session.hpp"
#include <agentluo/contracts/sync.hpp>

namespace agentluo::replay::detail {
std::string load_media_path(ISyncService&, const Request&, const std::string& uuid, const std::string& purpose);
}
