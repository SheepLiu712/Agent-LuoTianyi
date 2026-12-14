#pragma once
#include "audio_callbacks.hpp"
#include "backends.hpp"
#include "recording_buffer.hpp"

namespace agentluo::audio::detail {
// Service serializes all ownership transitions, including replacement of the backend.
class CaptureController {
    AudioCallbacks& callbacks_;
    std::string owner_;
    std::atomic<bool> failed_{};
    RecordingBuffer recording_;

  public:
    explicit CaptureController(AudioCallbacks& callbacks) : callbacks_(callbacks) {
    }
    bool start(IAudioBackend& backend, const std::string& owner, int rate, int channels,
               AudioCaptureCallback callback, AudioCaptureErrorCallback on_error);
    void stop(IAudioBackend& backend, const std::string& owner);
    void reset(IAudioBackend& backend);
    void start_recording(IAudioBackend& backend, int rate, AudioMemoryBudget& budget, const MemoryLimits& limits);
    std::vector<std::byte> stop_recording(IAudioBackend& backend);
};
}
