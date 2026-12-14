#include <agentluo/kernel/module.hpp>
#include <stdexcept>

namespace agentluo {
ModuleContext::ModuleContext(EventBus& events, ServiceRegistry& services, ModuleConfig config,
                             std::shared_ptr<OwnerDispatcher> dispatcher, RuntimePaths paths)
    : events_(events), services_(services), config_(std::move(config)), paths_(std::move(paths)),
      dispatcher_(std::move(dispatcher)) {
    if (!dispatcher_)
        throw std::invalid_argument("module requires an owner dispatcher");
}
}
