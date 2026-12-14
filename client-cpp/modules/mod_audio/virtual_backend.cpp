#include "virtual_backend.hpp"

namespace agentluo::audio::detail {
void VirtualAudioBackend::append(std::span<const std::byte> bytes) {
    // The converter emits PCM16 frames in the retained output format, which
    // can differ from the latest input's channel count or sample rate.
    const auto frame_bytes = static_cast<std::size_t>(channels_) * kPcmSampleBytes;
    const auto capacity = limit_bytes_ / frame_bytes * frame_bytes;
    current_stream_bytes_ = std::min(capacity, current_stream_bytes_ + bytes.size());
    if (!capacity)
        return;
    if (bytes.size() >= capacity) {
        playback_.assign(bytes.end() - capacity, bytes.end());
        return;
    }
    if (playback_.size() > capacity - bytes.size())
        playback_.erase(playback_.begin(),
                        playback_.begin() +
                            static_cast<std::ptrdiff_t>(playback_.size() - (capacity - bytes.size())));
    playback_.insert(playback_.end(), bytes.begin(), bytes.end());
}

VirtualAudioBackend::VirtualAudioBackend(const Json& config)
    : limit_bytes_(MemoryLimits(config).virtual_bytes) {
    playback_.reserve(limit_bytes_);
}

std::string VirtualAudioBackend::name() const {
    return "virtual";
}

void VirtualAudioBackend::begin_stream(const std::string& id) {
    std::lock_guard lock(mutex_);
    if (playback_.empty()) {
        capture_stream_ = id;
        mixed_capture_ = false;
    } else if (capture_stream_ != id) {
        mixed_capture_ = true;
    }
}

bool VirtualAudioBackend::clear_idle_capture(const std::string& selector) {
    // An idle interrupt is still a diagnostic barrier. Never erase another stream's history.
    std::lock_guard lock(mutex_);
    if (!playback_.empty() && (mixed_capture_ || !matches_stream(capture_stream_, selector)))
        return false;
    ++flush_count_;
    playback_.clear();
    current_stream_bytes_ = 0;
    output_format_set_ = false;
    return true;
}

void VirtualAudioBackend::write(std::span<const std::byte> bytes, int sample_rate_hz, int channels) {
    std::lock_guard lock(mutex_);
    // Validate before committing a format, even with capture disabled. An
    // invalid first write must not poison subsequent empty WAV exports.
    audio_format::validate(sample_rate_hz, channels, bytes.size());
    if (bytes.empty())
        return;
    if (!output_format_set_) {
        sample_rate_hz_ = sample_rate_hz;
        channels_ = channels;
        output_format_set_ = true;
    }
    auto converted = playback_converter_.convert(bytes, sample_rate_hz, channels, sample_rate_hz_, channels_);
    append(converted);
}

void VirtualAudioBackend::finish_stream() {
    std::lock_guard lock(mutex_);
    auto tail = playback_converter_.finish();
    append(tail);
    current_stream_bytes_ = 0;
}

void VirtualAudioBackend::discard_stream() {
    std::lock_guard lock(mutex_);
    ++flush_count_;
    playback_.resize(playback_.size() - current_stream_bytes_);
    current_stream_bytes_ = 0;
    playback_converter_.reset();
    if (playback_.empty())
        output_format_set_ = false;
}

void VirtualAudioBackend::flush_playback() {
    std::lock_guard lock(mutex_);
    ++flush_count_;
    playback_.clear();
    current_stream_bytes_ = 0;
    playback_converter_.reset();
    output_format_set_ = false;
}

void VirtualAudioBackend::start_capture(int sample_rate_hz, int channels, Callback callback, AudioCaptureErrorCallback) {
    std::lock_guard lock(mutex_);
    capture_sample_rate_hz_ = sample_rate_hz;
    capture_channels_ = channels;
    callback_ = std::move(callback);
}

void VirtualAudioBackend::stop_capture() {
    std::unique_lock lock(mutex_);
    callback_ = {};
    quiet_.wait(lock, [this] { return injections_ == 0; });
}

void VirtualAudioBackend::inject(std::span<const std::byte> bytes, int sample_rate_hz) {
    std::unique_lock lock(mutex_);
    if (!callback_)
        return;
    auto callback = callback_;
    const auto rate = capture_sample_rate_hz_;
    const auto channels = capture_channels_;
    ++injections_;
    lock.unlock();
    struct Injection {
        VirtualAudioBackend& backend;
        ~Injection() {
            std::lock_guard lock(backend.mutex_);
            --backend.injections_;
            backend.quiet_.notify_all();
        }
    } injection{*this};
    PcmConverter converter;
    const std::size_t chunk_bytes =
        static_cast<std::size_t>(rate / kCaptureChunksPerSecond) * kPcmSampleBytes * channels;
    std::vector<std::byte> pending;
    pending.reserve(chunk_bytes);
    auto deliver = [&](std::span<const std::byte> pcm) {
        for (std::size_t offset_bytes = 0; offset_bytes < pcm.size();) {
            const auto count = std::min(chunk_bytes - pending.size(), pcm.size() - offset_bytes);
            pending.insert(pending.end(), pcm.begin() + offset_bytes, pcm.begin() + offset_bytes + count);
            offset_bytes += count;
            if (pending.size() == chunk_bytes) {
                callback(pending);
                pending.clear();
            }
        }
    };
    for (std::size_t offset = 0; offset < bytes.size(); offset += 256) {
        auto pcm = converter.convert(bytes.subspan(offset, std::min<std::size_t>(256, bytes.size() - offset)),
                                     sample_rate_hz,
                                     1,
                                     rate,
                                     channels);
        deliver(pcm);
    }
    deliver(converter.finish());
    if (!pending.empty())
        callback(pending);
}

std::vector<std::byte> VirtualAudioBackend::captured() const {
    std::lock_guard lock(mutex_);
    return playback_;
}

std::vector<std::byte> VirtualAudioBackend::captured_wav() const {
    std::lock_guard lock(mutex_);
    return audio_format::wav(playback_, sample_rate_hz_, channels_);
}

std::size_t VirtualAudioBackend::flush_count() const {
    std::lock_guard lock(mutex_);
    return flush_count_;
}

}
