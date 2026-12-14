#pragma once
#include "mailbox.hpp"
#include "wire.hpp"

namespace agentluo::call::detail {
class CaptureIngress : public std::enable_shared_from_this<CaptureIngress> {
    Mailbox& mailbox_;
    std::shared_ptr<IAudioService> audio_;
    std::atomic<bool> capturing_{}, muted_{};
    bool owned_{};
    std::atomic<std::uint64_t> socket_generation_{}, bound_generation_{};
    // session -> capture_control -> audio backend. Callbacks only take the PCM
    // queue lock, release it, then notify mailbox_; neither lock calls services.
    // Never hold transmit while joining/stopping the audio backend.
    std::mutex capture_control_mutex_;
    // Audio callbacks only copy into this bounded ingress. The existing serial
    // consumer is the sole sender and validates identity before each frame.
    struct CaptureFrame {
        std::uint64_t connection{}, identity_generation{}, epoch{};
        std::vector<std::byte> pcm;
    };
    static constexpr std::size_t kCaptureMailboxBytes = 256 * 1024;
    static constexpr std::size_t kCaptureMailboxFrames = 1024;
    std::mutex capture_mailbox_mutex_;
    std::deque<CaptureFrame> capture_mailbox_;
    std::size_t capture_mailbox_bytes_{};
    bool capture_mailbox_failed_{};
    std::atomic<std::uint64_t> capture_epoch_{};

  public:
    CaptureIngress(Mailbox& mailbox, std::shared_ptr<IAudioService> audio)
        : mailbox_(mailbox), audio_(std::move(audio)) {
    }
    void start_uplink_capture(std::uint64_t connection_, std::uint64_t identity);
    void stop_capture();
    std::optional<std::vector<std::byte>> take(std::uint64_t generation, std::uint64_t identity);
    bool muted() const {
        return muted_;
    }
    void mute(bool value) {
        muted_ = value;
    }
    bool active() const {
        return capturing_;
    }
};
} // namespace agentluo::call::detail
