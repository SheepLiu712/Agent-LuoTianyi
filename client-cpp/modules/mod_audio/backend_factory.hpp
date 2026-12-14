/**
 * 依赖：ALSA 与虚拟后端适配器；功能：按既有配置选择设备后端，不引入自动降级或设备重选。
 */
#pragma once
#include <agentluo/contracts/json.hpp>
#include "backends.hpp"
#include <memory>

namespace agentluo::audio::detail {
std::shared_ptr<IAudioBackend> make_backend(const std::string& name, const Json& config);
}
