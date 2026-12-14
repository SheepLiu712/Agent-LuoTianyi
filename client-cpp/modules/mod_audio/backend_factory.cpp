#include "backend_factory.hpp"
#include "alsa_backend.hpp"
#include "virtual_backend.hpp"

namespace agentluo::audio::detail {
std::shared_ptr<IAudioBackend> make_backend(const std::string& name, const Json& config) {
    if (name == "virtual")
        return std::make_shared<VirtualAudioBackend>(config);
    if (name == "alsa")
        return std::make_shared<AlsaAudioBackend>(config);
    throw std::invalid_argument("backend must be alsa or virtual");
}
} // 命名空间 agentluo::audio::detail
