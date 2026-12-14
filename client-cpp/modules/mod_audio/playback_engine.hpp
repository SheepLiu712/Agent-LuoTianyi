#pragma once
#include "audio_callbacks.hpp"
#include "audio_memory_budget.hpp"
#include "backends.hpp"
#include <condition_variable>
#include <deque>
#include <optional>
#include <set>
#include <thread>

namespace agentluo::audio::detail {
class PlaybackEngine {
    struct PlaybackChunk {
        std::string id;
        AudioMemoryBudget::Reservation reservation;
        std::vector<std::byte> pcm;
        int rate, channels;
        bool final;
    };
    AudioCallbacks& callbacks_;
    AudioMemoryBudget& budget_;
    const std::size_t limit_;
    std::shared_ptr<IAudioBackend> backend_;
    std::mutex mutex_;
    std::condition_variable ready_;
    std::deque<PlaybackChunk> queue_;
    std::size_t retained_pcm_{};
    std::set<std::string> open_streams_;
    std::optional<std::string> device_stream_;
    bool busy_{}, draining_{}, stopped_{};
    std::atomic<bool> interrupted_{};
    std::atomic<float> volume_{1};
    std::thread worker_;

    void publish_lip_sync(float value);
    double scale_samples(std::vector<std::byte>& scaled) const;
    void render_chunk(const PlaybackChunk& chunk);
    void playback_loop();
    void remove_queued(const std::string& id);

  public:
    struct Cancellation {
        std::vector<std::string> streams;
        bool reset_lip{};
        std::exception_ptr error;
    };
    PlaybackEngine(AudioCallbacks&, AudioMemoryBudget&, std::size_t, std::shared_ptr<IAudioBackend>);
    void set_volume(float value);
    void enqueue(std::string id, std::span<const std::byte> bytes, int rate, int channels, bool final);
    Cancellation cancel_and_drain_playback(const std::string* selector, std::shared_ptr<IAudioBackend> replacement = {},
                                           bool shutdown = false);
    void publish_cancellation(const Cancellation& result);
};
}
