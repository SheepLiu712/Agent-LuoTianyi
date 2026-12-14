#include "alsa_backend.hpp"

namespace agentluo::audio::alsa {
constexpr unsigned kDeviceLatencyUs = 50000;
constexpr auto kDeviceRetryInterval = std::chrono::milliseconds(2);
constexpr auto kPlaybackDrainTimeout = std::chrono::seconds(2);
void check_result(int result, const char* operation) {
    if (result < 0)
        throw std::runtime_error(std::string(operation) + ": " + std::to_string(result));
}
}

namespace agentluo::audio::detail {
void AlsaAudioBackend::open_playback() {
    if (playback_)
        return;
    alsa::check_result(snd_pcm_open(&playback_, playback_device_.c_str(), SND_PCM_STREAM_PLAYBACK, SND_PCM_NONBLOCK),
          "snd_pcm_open playback");
    const int result = snd_pcm_set_params(playback_,
                                          SND_PCM_FORMAT_S16_LE,
                                          SND_PCM_ACCESS_RW_INTERLEAVED,
                                          channels_,
                                          sample_rate_hz_,
                                          1,
                                          alsa::kDeviceLatencyUs);
    if (result < 0) {
        snd_pcm_close(playback_);
        playback_ = nullptr;
        alsa::check_result(result, "snd_pcm_set_params");
    }
}

AlsaAudioBackend::~AlsaAudioBackend() {
    stop_capture();
    std::lock_guard lock(playback_mutex_);
    if (playback_)
        snd_pcm_close(playback_);
}

std::string AlsaAudioBackend::name() const {
    return "alsa";
}

void AlsaAudioBackend::write_converted(std::span<const std::byte> pcm) {
    if (cancelled_)
        return;
    const auto generation = generation_.load();
    std::size_t frames = pcm.size() / (channels_ * kPcmSampleBytes), frame_offset = 0;
    while (frame_offset < frames && generation == generation_.load() && !cancelled_) {
        snd_pcm_sframes_t frames_written;
        {
            std::lock_guard lock(playback_mutex_);
            if (generation != generation_.load())
                return;
            open_playback();
            frames_written = snd_pcm_writei(
                playback_, pcm.data() + frame_offset * channels_ * kPcmSampleBytes, frames - frame_offset);
            if (frames_written < 0 && frames_written != -EAGAIN) {
                alsa::check_result(snd_pcm_recover(playback_, static_cast<int>(frames_written), 1), "snd_pcm_recover");
                frames_written = 0;
            }
        }
        if (frames_written > 0)
            frame_offset += static_cast<std::size_t>(frames_written);
        else
            std::this_thread::sleep_for(alsa::kDeviceRetryInterval);
    }
}

void AlsaAudioBackend::write(std::span<const std::byte> buffer, int sample_rate_hz, int channels) {
    if (cancelled_)
        return;
    auto pcm = playback_converter_.convert(buffer, sample_rate_hz, channels, sample_rate_hz_, channels_);
    write_converted(pcm);
}

void AlsaAudioBackend::finish_stream() {
    auto tail = playback_converter_.finish();
    write_converted(tail);
    const auto deadline = std::chrono::steady_clock::now() + alsa::kPlaybackDrainTimeout;
    while (!cancelled_) {
        int result;
        {
            std::lock_guard lock(playback_mutex_);
            if (!playback_ || cancelled_)
                return;
            result = snd_pcm_drain(playback_);
            if (result == 0) {
                alsa::check_result(snd_pcm_prepare(playback_), "prepare after drain");
                return;
            }
        }
        if (result != -EAGAIN)
            alsa::check_result(result, "snd_pcm_drain");
        if (std::chrono::steady_clock::now() >= deadline)
            throw std::runtime_error("ALSA playback drain timeout");
        std::this_thread::sleep_for(alsa::kDeviceRetryInterval);
    }
}

void AlsaAudioBackend::cancel_write() {
    cancelled_ = true;
    ++generation_;
}

void AlsaAudioBackend::flush_playback() {
    ++generation_;
    ++flush_count_;
    std::lock_guard lock(playback_mutex_);
    int result = 0;
    if (playback_) {
        snd_pcm_drop(playback_);
        result = snd_pcm_prepare(playback_);
        if (result < 0) {
            snd_pcm_close(playback_);
            playback_ = nullptr;
        }
    }
    playback_converter_.reset();
    cancelled_ = false;
    alsa::check_result(result, "snd_pcm_prepare");
}

void AlsaAudioBackend::start_capture(int target_sample_rate_hz, int channels, Callback callback, AudioCaptureErrorCallback on_error) {
    stop_capture();
    audio_format::validate(target_sample_rate_hz, channels, 0);
    snd_pcm_t* device{};
    alsa::check_result(snd_pcm_open(&device, capture_device_.c_str(), SND_PCM_STREAM_CAPTURE, SND_PCM_NONBLOCK),
          "snd_pcm_open capture");
    std::unique_ptr<snd_pcm_t, decltype(&snd_pcm_close)> guard(device, snd_pcm_close);
    // ALSA plug 层适配设备，回调接收请求采样率和声道数的 PCM16。
    alsa::check_result(snd_pcm_set_params(device,
                             SND_PCM_FORMAT_S16_LE,
                             SND_PCM_ACCESS_RW_INTERLEAVED,
                             channels,
                             target_sample_rate_hz,
                             1,
                             alsa::kDeviceLatencyUs),
          "snd_pcm_set_params capture");
    capturing_ = true;
    try {
        const auto frame_bytes = static_cast<std::size_t>(channels) * kPcmSampleBytes;
        std::vector<std::byte> buffer(target_sample_rate_hz / kCaptureChunksPerSecond * frame_bytes);
        capture_thread_ = std::thread([this, device = std::move(guard), buffer = std::move(buffer), frame_bytes,
                                       callback = std::move(callback), on_error = std::move(on_error)]() mutable {
            try {
                while (capturing_) {
                    const auto frames = snd_pcm_readi(device.get(), buffer.data(), buffer.size() / frame_bytes);
                    if (frames > 0)
                        callback(std::span<const std::byte>(buffer).first(frames * frame_bytes));
                    else if (frames == -EAGAIN || frames == 0)
                        std::this_thread::sleep_for(alsa::kDeviceRetryInterval);
                    else
                        alsa::check_result(snd_pcm_recover(device.get(), static_cast<int>(frames), 1),
                                           "snd_pcm_recover capture");
                }
            } catch (const std::exception& error) {
                if (capturing_.exchange(false) && on_error)
                    on_error(error.what());
            }
            capturing_ = false;
        });
    } catch (...) {
        capturing_ = false;
        throw;
    }
}

void AlsaAudioBackend::stop_capture() {
    capturing_ = false;
    if (capture_thread_.joinable())
        capture_thread_.join();
}

std::size_t AlsaAudioBackend::flush_count() const {
    return flush_count_.load();
}

}
