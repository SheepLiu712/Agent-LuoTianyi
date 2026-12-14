#include "playback_engine.hpp"
#include <cmath>
#include <chrono>

namespace agentluo::audio::detail {
constexpr std::size_t kMaxQueuedChunks = 256;
constexpr int kLipSyncFramesPerSecond = 60;
constexpr double kPcmNormalizationScale = 32768.0;

PlaybackEngine::PlaybackEngine(AudioCallbacks& callbacks, AudioMemoryBudget& budget, std::size_t limit,
                               std::shared_ptr<IAudioBackend> backend)
    : callbacks_(callbacks), budget_(budget), limit_(limit), backend_(std::move(backend)),
      worker_([this] { playback_loop(); }) {
}

void PlaybackEngine::publish_lip_sync(float value) {
    const auto timestamp = std::chrono::duration<double>(std::chrono::system_clock::now().time_since_epoch());
    callbacks_.publish(LipSyncFrameEvent{value, timestamp.count(), value});
}

double PlaybackEngine::scale_samples(std::vector<std::byte>& scaled) const {
    double squares = 0;
    const float volume = volume_.load();
    for (std::size_t offset_bytes = 0; offset_bytes < scaled.size(); offset_bytes += kPcmSampleBytes) {
        const auto encoded_sample =
            static_cast<std::uint16_t>(audio_format::le(scaled, offset_bytes, kPcmSampleBytes));
        const auto sample = static_cast<std::int16_t>(encoded_sample);
        const auto scaled_sample = static_cast<std::int16_t>(sample * volume);
        audio_format::put(scaled, offset_bytes, static_cast<std::uint16_t>(scaled_sample), kPcmSampleBytes);
        const double normalized = scaled_sample / kPcmNormalizationScale;
        squares += normalized * normalized;
    }
    return squares;
}

void PlaybackEngine::set_volume(float value) {
    if (!std::isfinite(value))
        throw std::invalid_argument("invalid volume");
    volume_ = std::clamp(value, 0.f, 1.f);
}

void PlaybackEngine::enqueue(std::string id, std::span<const std::byte> bytes, int rate, int channels, bool final) {
    audio_format::validate(rate, channels, bytes.size());
    if (bytes.empty() && !final)
        return;
    if (id.size() > 256)
        throw std::invalid_argument("audio stream id too long");
    const auto frame_bytes = static_cast<std::size_t>(channels) * kPcmSampleBytes;
    const auto block = MemoryLimits::kChunkBytes / frame_bytes * frame_bytes;
    const auto blocks = std::max<std::size_t>(1, bytes.size() / block + (bytes.size() % block != 0));
    std::lock_guard lock(mutex_);
    if (stopped_)
        throw std::runtime_error("audio stopped");
    if (blocks > kMaxQueuedChunks - queue_.size() || bytes.size() > limit_ - retained_pcm_ ||
        (open_streams_.size() >= kMaxQueuedChunks && !open_streams_.contains(id)))
        throw std::length_error("MEMORY_BUDGET_EXCEEDED: audio playback");
    const auto original = queue_.size();
    try {
        for (std::size_t index = 0; index < blocks; ++index) {
            const auto part = bytes.subspan(index * block, std::min(block, bytes.size() - index * block));
            queue_.push_back({id, {budget_, part.size()}, {part.begin(), part.end()}, rate, channels,
                              final && index + 1 == blocks});
        }
        open_streams_.insert(id);
        retained_pcm_ += bytes.size();
    } catch (...) {
        while (queue_.size() > original)
            queue_.pop_back();
        throw;
    }
    ready_.notify_all();
}

void PlaybackEngine::render_chunk(const PlaybackChunk& chunk) {
    const auto frame_bytes = static_cast<std::size_t>(chunk.channels) * kPcmSampleBytes;
    const auto window = chunk.rate / kLipSyncFramesPerSecond * frame_bytes;
    auto deadline = std::chrono::steady_clock::now();
    for (std::size_t offset = 0; offset < chunk.pcm.size() && !interrupted_; offset += window) {
        const auto count = std::min(window, chunk.pcm.size() - offset);
        std::vector<std::byte> scaled(chunk.pcm.begin() + offset, chunk.pcm.begin() + offset + count);
        const double squares = scale_samples(scaled);
        backend_->write(scaled, chunk.rate, chunk.channels);
        if (interrupted_)
            return;
        publish_lip_sync(static_cast<float>(std::sqrt(squares / (count / kPcmSampleBytes))));
        deadline += std::chrono::microseconds(count * 1000000LL / (chunk.rate * frame_bytes));
        std::unique_lock lock(mutex_);
        ready_.wait_until(lock, deadline, [this] { return interrupted_.load(); });
    }
    if (chunk.final && !interrupted_)
        backend_->finish_stream();
}

void PlaybackEngine::remove_queued(const std::string& id) {
    std::erase_if(queue_, [&](const PlaybackChunk& chunk) {
        if (chunk.id != id)
            return false;
        retained_pcm_ -= chunk.pcm.size();
        return true;
    });
}

void PlaybackEngine::playback_loop() {
    ResourceScope scope(callbacks_.identity);
    std::unique_lock lock(mutex_);
    for (;;) {
        ready_.wait(lock, [this] { return stopped_ || (!draining_ && !queue_.empty()); });
        if (stopped_)
            return;
        // Drain the previous converter/device before handing it to another stream.
        // A non-final stream remains cancellable even between consecutive blocks.
        const bool switching = device_stream_ && *device_stream_ != queue_.front().id;
        const bool starting = !device_stream_;
        std::optional<PlaybackChunk> chunk;
        if (!switching) {
            chunk.emplace(std::move(queue_.front()));
            queue_.pop_front();
            device_stream_ = chunk->id;
        }
        const auto id = *device_stream_;
        busy_ = true;
        lock.unlock();
        std::string error;
        try {
            if (starting)
                backend_->begin_stream(id);
            if (switching)
                backend_->finish_stream();
            else
                render_chunk(*chunk);
        } catch (const std::exception& failure) {
            error = failure.what();
            try {
                backend_->discard_stream();
            } catch (const std::exception& cleanup) {
                error += std::string("; ") + cleanup.what();
            }
        }
        lock.lock();
        const bool terminal = !interrupted_ && (!error.empty() || (chunk && chunk->final));
        if (chunk) {
            retained_pcm_ -= chunk->pcm.size();
            chunk.reset();
        }
        if (terminal) {
            if (!error.empty())
                remove_queued(id);
            if (std::none_of(queue_.begin(), queue_.end(), [&](const auto& item) { return item.id == id; }))
                open_streams_.erase(id);
            lock.unlock();
            publish_lip_sync(0);
            const auto outcome = error.empty() ? AudioPlaybackOutcome::Completed : AudioPlaybackOutcome::Failed;
            callbacks_.publish(AudioPlaybackStateEvent{id, outcome, error});
            if (!error.empty())
                callbacks_.publish(SystemAlertEvent{"error", "AUDIO_PLAYBACK", error});
            lock.lock();
        }
        if (switching || terminal)
            device_stream_.reset();
        busy_ = false;
        ready_.notify_all();
    }
}

PlaybackEngine::Cancellation PlaybackEngine::cancel_and_drain_playback(
    const std::string* selector, std::shared_ptr<IAudioBackend> replacement, bool shutdown) {
    const auto matches = [&](const std::string& id) {
        return !selector || matches_stream(id, *selector);
    };
    Cancellation result;
    std::unique_lock lock(mutex_);
    for (const auto& id : open_streams_)
        if (matches(id))
            result.streams.push_back(id);
    for (const auto& id : result.streams) {
        remove_queued(id);
        open_streams_.erase(id);
    }
    if (selector && !device_stream_) {
        result.reset_lip = backend_->clear_idle_capture(*selector);
        return result;
    }
    if (selector && !matches(*device_stream_))
        return result;
    draining_ = true;
    stopped_ = shutdown;
    interrupted_ = true;
    ready_.notify_all();
    backend_->cancel_write();
    ready_.wait(lock, [this] { return !busy_; });
    device_stream_.reset();
    result.reset_lip = true;
    try {
        if (selector)
            backend_->discard_stream();
        else
            backend_->flush_playback();
        if (replacement)
            backend_ = std::move(replacement);
    } catch (...) {
        result.error = std::current_exception();
    }
    interrupted_ = false;
    draining_ = false;
    lock.unlock();
    ready_.notify_all();
    if (shutdown)
        worker_.join();
    return result;
}

void PlaybackEngine::publish_cancellation(const Cancellation& result) {
    if (result.reset_lip)
        publish_lip_sync(0);
    for (const auto& id : result.streams)
        callbacks_.publish(AudioPlaybackStateEvent{id, AudioPlaybackOutcome::Cancelled, {}});
    if (result.error)
        std::rethrow_exception(result.error);
}
}
