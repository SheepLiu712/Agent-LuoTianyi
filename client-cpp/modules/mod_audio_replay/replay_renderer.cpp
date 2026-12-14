#include "replay_renderer.hpp"

namespace agentluo::replay::detail {
ReplayRenderer::ReplayRenderer(ReplaySession& session, IAudioService& audio, Request request)
    : session_(session), audio_(audio), request_(std::move(request)) {
}

bool ReplayRenderer::enqueue(std::unique_lock<std::mutex>& lock, std::span<const std::byte> pcm, bool final) {
    const auto id = session_.status.stream_id;
    lock.unlock();
    audio_.play_pcm_stream_chunk(id, pcm, rate_, channels_, final);
    lock.lock();
    if (session_.status.stream_id == id && !request_->cancelled())
        return true;
    if (request_->completed || request_->stream_to_drain == id)
        return false;
    // A pause/stop may have drained the old stream immediately before the enqueue.
    lock.unlock();
    audio_.cancel_playback_stream(id);
    lock.lock();
    return false;
}

void ReplayRenderer::render(Pcm pcm, double duration, const std::function<void()>& accepted) {
    audio_format::validate(pcm.sample_rate_hz, pcm.channels, pcm.bytes.size());
    if (pcm.bytes.size() > 64 * 1024)
        throw std::length_error("MEMORY_BUDGET_EXCEEDED: replay decode chunk");
    if (pcm.bytes.empty())
        return;
    rate_ = pcm.sample_rate_hz;
    channels_ = pcm.channels;
    const auto frames = pcm.bytes.size() / (channels_ * kPcmSampleBytes);
    double position = 0;
    std::unique_lock lock(session_.mutex);
    auto& status = session_.status;
    if (!request_->cancelled() && std::isfinite(duration) && duration > 0 && duration < 86400 * 365)
        status.duration_ms = static_cast<std::int64_t>(duration * 1000);
    while (position < frames && session_.await_playing(lock, request_)) {
        const auto generation = session_.generation;
        const auto speed = status.speed;
        const auto count = std::min<std::size_t>(rate_ / 50, std::ceil((frames - position) / speed));
        auto chunk = speed_chunk(pcm, frames, position, count, speed, status.volume);
        if (!enqueue(lock, chunk, false))
            continue;
        accepted();
        // A pause discards the current block. Retry it on resume (at most 20 ms).
        if (session_.wake.wait_for(lock, std::chrono::microseconds(count * 1000000LL / rate_),
                                   [&] { return generation != session_.generation; }))
            continue;
        position = std::min<double>(frames, position + count * speed);
        status.progress_ms = static_cast<std::int64_t>((rendered_frames_ + position) * 1000 / rate_);
    }
    rendered_frames_ += frames;
}

void ReplayRenderer::finish() {
    std::unique_lock lock(session_.mutex);
    while (session_.await_playing(lock, request_)) {
        if (!rate_)
            throw std::runtime_error("empty message audio");
        session_.status.duration_ms = static_cast<std::int64_t>(rendered_frames_ * 1000 / rate_);
        const auto generation = session_.generation;
        if (enqueue(lock, {}, true) && session_.wait_for_playback_terminal_state(lock, request_, generation))
            return;
    }
}
}
