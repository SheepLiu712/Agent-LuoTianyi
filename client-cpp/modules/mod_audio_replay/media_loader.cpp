#include "media_loader.hpp"

namespace agentluo::replay::detail {
std::string load_media_path(ISyncService& sync, const Request& request, const std::string& uuid,
                            const std::string& purpose) {
    auto await = [&](std::future<std::string> path) {
        while (!request->cancelled()) {
            if (path.wait_for(std::chrono::milliseconds(10)) == std::future_status::ready)
                return path.get();
        }
        throw std::runtime_error("replay cancelled");
    };
    if (request->cancelled())
        throw std::runtime_error("replay cancelled");
    auto path = await(sync.get_media_path(uuid, purpose));
    if (path.empty() && !request->cancelled())
        path = await(sync.fetch_media_if_needed(uuid, purpose));
    if (path.empty())
        throw std::runtime_error("message audio unavailable");
    return path;
}
}
