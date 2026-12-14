#include "audio_service.hpp"
#include "backend_factory.hpp"
#include <filesystem>

namespace agentluo::audio::detail {
static std::size_t diagnostic_bytes(const std::string& name, const MemoryLimits& limits) {
    return name == "virtual" ? 3 * limits.virtual_bytes + 128 : 0;
}

AudioService::AudioService(EventBus& events, Json config)
    : config_(std::move(config)), limits_(config_), budget_(limits_),
      virtual_memory_(budget_, diagnostic_bytes(config_.value("backend", "alsa"), limits_)), callbacks_(events),
      backend_(make_backend(config_.value("backend", "alsa"), config_)), capture_(callbacks_),
      playback_(callbacks_, budget_, limits_.playback_bytes, backend_.load()) {
}

AudioService::~AudioService() {
    stop();
}

std::shared_ptr<IAudioBackend> AudioService::require_backend() const {
    callbacks_.require_control_thread();
    auto backend = backend_.load();
    if (!backend)
        throw std::runtime_error("audio stopped");
    return backend;
}

void AudioService::stop() {
    std::unique_lock lock(control_mutex_);
    auto old = backend_.exchange({});
    if (!old)
        return;
    capture_.reset(*old);
    auto result = playback_.cancel_and_drain_playback(nullptr, {}, true);
    lock.unlock();
    try {
        playback_.publish_cancellation(result);
    } catch (const std::exception& error) {
        callbacks_.publish(SystemAlertEvent{"error", "AUDIO_STOP", error.what()});
    }
}

std::string AudioService::backend() const {
    return require_backend()->name();
}

void AudioService::set_backend(std::string name) {
    callbacks_.require_control_thread();
    std::unique_lock lock(control_mutex_);
    auto old = require_backend();
    AudioMemoryBudget::Reservation memory(budget_, diagnostic_bytes(name, limits_));
    auto replacement = make_backend(name, config_);
    capture_.reset(*old);
    auto result = playback_.cancel_and_drain_playback(nullptr, replacement);
    if (!result.error) {
        backend_ = std::move(replacement);
        old.reset();
        virtual_memory_ = std::move(memory);
    }
    lock.unlock();
    playback_.publish_cancellation(result);
}

void AudioService::cancel(const std::string* selector) {
    callbacks_.require_control_thread();
    std::unique_lock lock(control_mutex_);
    require_backend();
    auto result = playback_.cancel_and_drain_playback(selector);
    lock.unlock();
    playback_.publish_cancellation(result);
}

void AudioService::flush_playback() {
    cancel(nullptr);
}
void AudioService::cancel_playback_stream(const std::string& selector) {
    cancel(&selector);
}
void AudioService::set_volume(float value) {
    callbacks_.require_control_thread();
    playback_.set_volume(value);
}
void AudioService::play_pcm(std::span<const std::byte> bytes, int rate, int channels) {
    play_pcm_stream_chunk("pcm", bytes, rate, channels, true);
}
void AudioService::play_pcm_stream_chunk(std::string id, std::span<const std::byte> bytes, int rate, int channels,
                                         bool final) {
    callbacks_.require_control_thread();
    playback_.enqueue(std::move(id), bytes, rate, channels, final);
}
void AudioService::play_wav_bytes(std::span<const std::byte> bytes) {
    if (bytes.size() > limits_.playback_bytes)
        throw std::length_error("MEMORY_BUDGET_EXCEEDED: WAV request");
    AudioMemoryBudget::Reservation memory(budget_, bytes.size());
    auto wav = audio_format::parse(bytes);
    play_pcm(wav.pcm, wav.sample_rate, wav.channels);
}
bool AudioService::try_start_capture(const std::string& owner, int rate, int channels, AudioCaptureCallback callback,
                                     AudioCaptureErrorCallback on_error) {
    callbacks_.require_control_thread();
    std::lock_guard lock(control_mutex_);
    return capture_.start(*require_backend(), owner, rate, channels, std::move(callback), std::move(on_error));
}
void AudioService::stop_capture_for_owner(const std::string& owner) {
    callbacks_.require_control_thread();
    std::lock_guard lock(control_mutex_);
    capture_.stop(*require_backend(), owner);
}
void AudioService::start_recording(int rate) {
    callbacks_.require_control_thread();
    std::lock_guard lock(control_mutex_);
    capture_.start_recording(*require_backend(), rate, budget_, limits_);
}
std::vector<std::byte> AudioService::stop_recording() {
    callbacks_.require_control_thread();
    std::lock_guard lock(control_mutex_);
    return capture_.stop_recording(*require_backend());
}
void AudioService::inject_input_pcm(std::span<const std::byte> bytes, int rate) {
    audio_format::validate(rate, 1, bytes.size());
    if (bytes.size() > limits_.recording_bytes)
        throw std::length_error("MEMORY_BUDGET_EXCEEDED: input injection");
    require_backend()->inject(bytes, rate);
}
void AudioService::inject_input_wav(std::string path) {
    const auto size = std::filesystem::file_size(path);
    if (size > limits_.recording_bytes)
        throw std::length_error("MEMORY_BUDGET_EXCEEDED: input WAV");
    AudioMemoryBudget::Reservation memory(budget_, 3 * size);
    auto wav = audio_format::parse(read_bytes(path, limits_.recording_bytes));
    inject_input_pcm(resample(wav.pcm, wav.sample_rate, wav.channels, wav.sample_rate, 1), wav.sample_rate);
}
std::vector<std::byte> AudioService::captured_playback_bytes() const {
    return require_backend()->captured();
}
void AudioService::save_captured_playback_wav(std::string path) const {
    write_bytes(path, require_backend()->captured_wav());
}
std::size_t AudioService::flush_count() const {
    return require_backend()->flush_count();
}
}
