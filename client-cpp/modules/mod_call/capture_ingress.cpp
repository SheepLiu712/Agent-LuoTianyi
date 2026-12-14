#include "capture_ingress.hpp"

namespace agentluo::call::detail {
using namespace std::chrono_literals;
void CaptureIngress::stop_capture() {
    std::lock_guard lock(capture_control_mutex_);
    capturing_ = false;
    ++capture_epoch_;
    {
        std::lock_guard lock(capture_mailbox_mutex_);
        capture_mailbox_.clear();
        capture_mailbox_bytes_ = 0;
    }
    if (std::exchange(owned_, false))
        audio_->stop_capture_for_owner("call");
}
void CaptureIngress::start_uplink_capture(std::uint64_t connection_, std::uint64_t identity) {
    std::lock_guard lock(capture_control_mutex_);
    if (owned_)
        return;
    socket_generation_ = connection_;
    bound_generation_ = identity;
    const auto epoch = ++capture_epoch_;
    {
        std::lock_guard queue_lock(capture_mailbox_mutex_);
        capture_mailbox_.clear();
        capture_mailbox_bytes_ = 0;
        capture_mailbox_failed_ = false;
    }
    auto on_pcm = [weak = weak_from_this(), identity_generation = identity, generation = connection_, epoch](
                      std::span<const std::byte> pcm) {
        auto self = weak.lock();
        if (!self || !self->capturing_)
            return;
        try {
            // Never take the auth barrier or transmit lock on the audio
            // thread: stop_capture may join this callback. Tag every copied
            // chunk so the consumer cannot send it across a call boundary.
            if (generation != self->socket_generation_.load() ||
                identity_generation != self->bound_generation_.load() || epoch != self->capture_epoch_.load())
                return;
            if (self->muted_)
                return;
            if (pcm.size() % 2)
                throw std::invalid_argument("unaligned capture PCM16");
            bool overflow = false;
            {
                std::lock_guard lock(self->capture_mailbox_mutex_);
                // Recheck after waiting for the queue: stop/start may have
                // retired this callback while a new call became active.
                if (!self->capturing_ || self->capture_mailbox_failed_ ||
                    generation != self->socket_generation_.load() || epoch != self->capture_epoch_.load())
                    return;
                const auto chunks = pcm.size() / kCaptureChunkBytes + (pcm.size() % kCaptureChunkBytes != 0);
                overflow = pcm.size() > kCaptureMailboxBytes - self->capture_mailbox_bytes_ ||
                           chunks > kCaptureMailboxFrames - self->capture_mailbox_.size();
                if (overflow)
                    self->capture_mailbox_failed_ = true;
                for (std::size_t offset = 0; offset < pcm.size() && self->capturing_;) {
                    if (overflow)
                        break;
                    const auto size = std::min<std::size_t>(kCaptureChunkBytes, pcm.size() - offset);
                    CaptureFrame frame;
                    frame.connection = generation;
                    frame.identity_generation = identity_generation;
                    frame.epoch = epoch;
                    frame.pcm.assign(pcm.begin() + offset, pcm.begin() + offset + size);
                    self->capture_mailbox_.push_back(std::move(frame));
                    self->capture_mailbox_bytes_ += size;
                    offset += size;
                }
            }
            if (overflow) {
                self->mailbox_.uplink_error(generation);
            } else if (!pcm.empty())
                self->mailbox_.capture_ready(generation);
        } catch (...) {
            bool current = false;
            {
                std::lock_guard lock(self->capture_mailbox_mutex_);
                current = generation == self->socket_generation_.load() && epoch == self->capture_epoch_.load();
                if (current)
                    self->capture_mailbox_failed_ = true;
            }
            if (current)
                self->mailbox_.uplink_error(generation);
        }
    };
    auto on_error = [weak = weak_from_this(), generation = connection_, epoch](const std::string&) {
        if (auto self = weak.lock(); self && self->capture_epoch_ == epoch)
            self->mailbox_.uplink_error(generation);
    };
    capturing_ = true;
    try {
        owned_ = audio_->try_start_capture("call", 16000, 1, std::move(on_pcm), std::move(on_error));
        if (!owned_)
            throw std::runtime_error("microphone busy: call capture rejected");
    } catch (...) {
        capturing_ = false;
        throw;
    }
}
std::optional<std::vector<std::byte>> CaptureIngress::take(std::uint64_t generation, std::uint64_t identity) {
    std::lock_guard lock(capture_mailbox_mutex_);
    while (!capture_mailbox_.empty() && !capture_mailbox_failed_ && capturing_) {
        auto frame = std::move(capture_mailbox_.front());
        capture_mailbox_.pop_front();
        capture_mailbox_bytes_ -= frame.pcm.size();
        if (!muted_ && frame.connection == generation && frame.identity_generation == identity &&
            frame.epoch == capture_epoch_)
            return std::move(frame.pcm);
    }
    return {};
}

} // namespace agentluo::call::detail
