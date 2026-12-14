/**
 * 依赖：音频服务类型与 PCM 管线；功能：定义设备适配接口，保持捕获、刷新和取消语义。
 */
#pragma once
#include <stdexcept>
#include <cstddef>
#include <functional>
#include <span>
#include <string>
#include <vector>
#include "pcm_pipeline.hpp"
#include <agentluo/contracts/audio.hpp>

namespace agentluo::audio::detail {
inline bool matches_stream(const std::string& id, const std::string& selector) {
    return selector.ends_with(':') ? id.starts_with(selector) : id == selector;
}

class IAudioBackend {
  public:
    using Callback = std::function<void(std::span<const std::byte>)>;
    virtual ~IAudioBackend() = default;
    virtual std::string name() const = 0;
    virtual void begin_stream(const std::string&) {
    }
    virtual bool clear_idle_capture(const std::string&) {
        return false;
    }
    virtual void write(std::span<const std::byte>, int, int) = 0;
    virtual void finish_stream() = 0;
    virtual void cancel_write() {
    }
    virtual void flush_playback() = 0;
    virtual void discard_stream() {
        flush_playback();
    }
    virtual void start_capture(int, int, Callback, AudioCaptureErrorCallback) = 0;
    virtual void stop_capture() = 0;
    virtual void inject(std::span<const std::byte>, int) {
        throw std::logic_error("input injection requires virtual backend");
    }
    virtual std::vector<std::byte> captured() const {
        return {};
    }
    virtual std::vector<std::byte> captured_wav() const {
        throw std::logic_error("capture requires virtual backend");
    }
    virtual std::size_t flush_count() const = 0;
};
} // 命名空间 agentluo::audio::detail
