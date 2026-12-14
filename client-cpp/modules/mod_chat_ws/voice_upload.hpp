#pragma once
#include "delivery_outbox.hpp"

namespace agentluo::chat::detail {
struct VoiceUpload {
    ChatContext& context_;
    DeliveryOutbox& deliveries_;
    auth_session::Snapshot snapshot;
    std::vector<std::byte> pcm;
    int sample_rate_hz;
    std::string id;
    Clock::time_point deadline = Clock::now() + wire::kMessageLifetime;
    Json operator()();
    static void validate_phase(const Json& payload);
};
} // namespace agentluo::chat::detail
