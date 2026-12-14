#include "capture_controller.hpp"

namespace agentluo::audio::detail {
bool CaptureController::start(IAudioBackend& backend, const std::string& owner, int rate, int channels,
                              AudioCaptureCallback callback, AudioCaptureErrorCallback on_error) {
    audio_format::validate(rate, channels, 0);
    if (owner.empty() || !callback)
        throw std::invalid_argument("capture requires an owner and callback");
    if (!owner_.empty() && owner_ != owner && !failed_)
        return false;
    backend.stop_capture();
    owner_ = owner;
    failed_ = false;
    const auto caller = current_resource_identity();
    try {
        backend.start_capture(rate, channels,
            [this, caller, callback = std::move(callback)](std::span<const std::byte> bytes) {
                ResourceScope resource(caller);
                AudioCallbacks::Scope scope(callbacks_);
                try {
                    callback(bytes);
                } catch (const std::exception& error) {
                    callbacks_.publish(SystemAlertEvent{"error", "AUDIO_CAPTURE", error.what()});
                } catch (...) {
                    callbacks_.publish(SystemAlertEvent{"error", "AUDIO_CAPTURE", "capture callback failed"});
                }
            },
            [this, caller, owner, on_error = std::move(on_error)](const std::string& detail) {
                failed_ = true;
                callbacks_.publish(AudioCaptureErrorEvent{owner, detail});
                if (on_error) {
                    ResourceScope resource(caller);
                    AudioCallbacks::Scope scope(callbacks_);
                    try {
                        on_error(detail);
                    } catch (...) {
                        callbacks_.publish(SystemAlertEvent{"error", "AUDIO_CAPTURE", "capture error callback failed"});
                    }
                }
            });
    } catch (...) {
        owner_.clear();
        throw;
    }
    return true;
}

void CaptureController::stop(IAudioBackend& backend, const std::string& owner) {
    if (owner_ == owner) {
        backend.stop_capture();
        owner_.clear();
    }
}

void CaptureController::reset(IAudioBackend& backend) {
    backend.stop_capture();
    owner_.clear();
    recording_.reset();
}

void CaptureController::start_recording(IAudioBackend& backend, int rate, AudioMemoryBudget& budget,
                                        const MemoryLimits& limits) {
    audio_format::validate(rate, 1, 0);
    if (!owner_.empty() && owner_ != "recording" && !failed_)
        throw std::runtime_error("microphone busy: " + owner_);
    reset(backend);
    recording_.begin(budget, limits);
    try {
        start(backend, "recording", rate, 1, [this](auto bytes) { recording_.append(bytes); }, {});
    } catch (...) {
        recording_.reset();
        throw;
    }
}

std::vector<std::byte> CaptureController::stop_recording(IAudioBackend& backend) {
    stop(backend, "recording");
    return recording_.finish();
}
}
