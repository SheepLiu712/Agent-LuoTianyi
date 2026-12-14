#pragma once
#include <cstddef>
#include <functional>
#include <span>
#include <string>
#include <vector>

namespace agentluo {
// 在任何实时 PCM 入队前同步发布；回放在发布返回前完成刷新。
struct LiveAudioPreemptEvent {
    static constexpr const char* kEventId = "agentluo.live_audio_preempt.v1";
    std::string source;
};

struct LipSyncFrameEvent {
    static constexpr const char* kEventId = "agentluo.lipsync_frame.v1";
    float mouth_open{};
    double timestamp{};
    float rms{};
};

// 最后一块渲染且设备排空后发布。刷新/取消绝不会使流进入完成状态。
enum class AudioPlaybackOutcome { Completed, Cancelled, Failed };

struct AudioPlaybackStateEvent {
    static constexpr const char* kEventId = "agentluo.audio_playback_state.v1";
    std::string stream_id;
    AudioPlaybackOutcome outcome;
    std::string error_message;
};

using AudioCaptureCallback = std::function<void(std::span<const std::byte>)>;
using AudioCaptureErrorCallback = std::function<void(const std::string&)>;

struct AudioCaptureErrorEvent {
    static constexpr const char* kEventId = "agentluo.audio_capture_error.v1";
    std::string owner_id, detail;
};

class IAudioService {
  public:
    // PCM 回调和音频 EventBus 订阅者在音频线程上同步运行。
    // 将服务控制操作调度到其他线程；重入调用会抛出 logic_error。
    static constexpr const char* kServiceId = "agentluo.audio.v1";
    virtual ~IAudioService() = default;
    virtual void play_pcm(std::span<const std::byte> data, int sample_rate, int channels) = 0;
    virtual void set_volume(float volume) = 0;
    virtual std::string backend() const = 0;
    virtual void set_backend(std::string name) = 0;
    virtual void flush_playback() = 0;
    virtual void play_pcm_stream_chunk(
        std::string stream_id, std::span<const std::byte> pcm_s16le, int sample_rate, int channels, bool is_final) = 0;
    virtual void play_wav_bytes(std::span<const std::byte> wav_bytes) = 0;
    virtual void start_recording(int sample_rate = 16000) = 0;
    virtual std::vector<std::byte> stop_recording() = 0;
    virtual void inject_input_pcm(std::span<const std::byte> samples, int sample_rate) = 0;
    virtual void inject_input_wav(std::string path) = 0;
    // 播放检查/导出属于虚拟后端的诊断功能。
    virtual std::vector<std::byte> captured_playback_bytes() const = 0;
    virtual void save_captured_playback_wav(std::string path) const = 0;
    virtual std::size_t flush_count() const = 0;
    // 以冒号结尾时按业务前缀匹配，其余按完整 ID 匹配（如 call:1 与 call:10）。
    virtual void cancel_playback_stream(const std::string& stream_id_or_prefix) = 0;
    // 其他所有者占用时返回 false。
    virtual bool try_start_capture(const std::string& owner_id,
                                   int sample_rate,
                                   int channels,
                                   AudioCaptureCallback callback,
                                   AudioCaptureErrorCallback on_error = {}) = 0;
    virtual void stop_capture_for_owner(const std::string& owner_id) = 0;
};
}
