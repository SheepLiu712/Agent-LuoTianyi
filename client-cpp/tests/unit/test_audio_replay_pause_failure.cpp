// Compile the real replay implementation with fake dependencies; no audio device or media file is needed.
#ifdef AGENTLUO_DYNAMIC_MODULES
#undef AGENTLUO_DYNAMIC_MODULES
#endif
#define AGENTLUO_DYNAMIC_MODULES 0
#include <agentluo/kernel/module_manager.hpp>
#include "../../modules/mod_audio_replay/module.cpp"
#include <gtest/gtest.h>
#include <array>
#include <chrono>
#include <condition_variable>
#include <future>
#include <memory>
#include <mutex>
#include <stdexcept>

namespace {
constexpr auto kTestDeadline = std::chrono::seconds(2);
constexpr int kTestSampleRate = 48000;
constexpr int kTestChannels = 1;
constexpr std::size_t kPcmFrameBytes = 2;

[[noreturn]] void unexpected_dependency_call() {
    throw std::logic_error("unexpected replay test dependency call");
}

class PauseFailureAudio final : public agentluo::IAudioService {
    mutable std::mutex mutex_;
    std::condition_variable flushed_;
    std::size_t flushes_{};

  public:
    bool wait_for_flushes(std::size_t count, std::chrono::seconds deadline = kTestDeadline) {
        std::unique_lock lock(mutex_);
        return flushed_.wait_for(lock, deadline, [&] {
            return flushes_ >= count;
        });
    }
    void flush_playback() override {
        unexpected_dependency_call();
    }
    bool try_start_capture(const std::string&, int, int, agentluo::AudioCaptureCallback,
                           agentluo::AudioCaptureErrorCallback) override {
        unexpected_dependency_call();
    }
    void stop_capture_for_owner(const std::string&) override {
        unexpected_dependency_call();
    }
    void cancel_playback_stream(const std::string& stream) override {
        EXPECT_TRUE(stream.starts_with("replay:"));
        {
            std::lock_guard lock(mutex_);
            ++flushes_;
        }
        flushed_.notify_all();
    }
    std::size_t flush_count() const override {
        std::lock_guard lock(mutex_);
        return flushes_;
    }
    void play_pcm_stream_chunk(std::string, std::span<const std::byte>, int, int, bool) override {
    }
    void play_pcm(std::span<const std::byte>, int, int) override {
        unexpected_dependency_call();
    }
    void set_volume(float) override {
        unexpected_dependency_call();
    }
    std::string backend() const override {
        unexpected_dependency_call();
    }
    void set_backend(std::string) override {
        unexpected_dependency_call();
    }
    void play_wav_bytes(std::span<const std::byte>) override {
        unexpected_dependency_call();
    }
    void start_recording(int) override {
        unexpected_dependency_call();
    }
    std::vector<std::byte> stop_recording() override {
        unexpected_dependency_call();
    }
    void inject_input_pcm(std::span<const std::byte>, int) override {
        unexpected_dependency_call();
    }
    void inject_input_wav(std::string) override {
        unexpected_dependency_call();
    }
    std::vector<std::byte> captured_playback_bytes() const override {
        unexpected_dependency_call();
    }
    void save_captured_playback_wav(std::string) const override {
        unexpected_dependency_call();
    }
};

class PauseFailureSync final : public agentluo::ISyncService {
  public:
    std::future<std::string> get_media_path(std::string, std::string) override {
        std::promise<std::string> result;
        result.set_value("gated-replay.pcm");
        return result.get_future();
    }
    std::future<agentluo::Json> synchronize() override {
        unexpected_dependency_call();
    }
    std::future<agentluo::HistoryPage> fetch_page(std::optional<std::int64_t>, std::size_t) override {
        unexpected_dependency_call();
    }
    std::future<void> apply_committed_message(std::string, std::int64_t, agentluo::ChatMessageItem) override {
        unexpected_dependency_call();
    }
    std::future<std::string> store_media(std::string, std::string, std::vector<std::byte>, std::string) override {
        unexpected_dependency_call();
    }
    std::future<std::string> fetch_media_if_needed(std::string, std::string) override {
        unexpected_dependency_call();
    }
    std::future<void> put_pending(agentluo::PendingRequest) override {
        unexpected_dependency_call();
    }
    std::future<void> confirm_pending(std::string, agentluo::Json) override {
        unexpected_dependency_call();
    }
    std::future<std::vector<agentluo::PendingRequest>> list_pending() override {
        unexpected_dependency_call();
    }
    std::future<void> remove_pending(std::string) override {
        unexpected_dependency_call();
    }
    std::future<std::vector<agentluo::ChatMessageItem>> cached_history(std::int64_t, std::size_t) override {
        unexpected_dependency_call();
    }
    std::future<agentluo::MediaCacheStats> cache_stats() override {
        unexpected_dependency_call();
    }
    std::future<void> set_cache_quota_mib(std::uint64_t) override {
        unexpected_dependency_call();
    }
    std::future<void> prune_cache(std::string) override {
        unexpected_dependency_call();
    }
};

class GatedPauseFailureCodec final : public agentluo::IStreamingAudioDecoderService {
    std::promise<void> at_end_;
    std::promise<void> release_;
    std::shared_future<void> released_ = release_.get_future().share();
    bool opened_{};

  public:
    std::future<void> reached_end() {
        return at_end_.get_future();
    }
    // Called only on the test thread, including failure cleanup.
    void open_gate() {
        if (!opened_) {
            opened_ = true;
            release_.set_value();
        }
    }
    void decode_stream(const std::string&,
                       int,
                       int,
                       const std::function<bool()>&,
                       const Sink& sink) override {
        const std::array<std::byte, kPcmFrameBytes> pcm{};
        sink(pcm, kTestSampleRate, kTestChannels, 1.0 / kTestSampleRate);
        // render() has returned; keep decode_stream from returning until pause and failure are established.
        at_end_.set_value();
        released_.wait();
    }
};

class PauseFailureCleanup {
    GatedPauseFailureCodec& codec_;
    ReplayModule& module_;

  public:
    PauseFailureCleanup(GatedPauseFailureCodec& codec, ReplayModule& module) : codec_(codec), module_(module) {
    }
    ~PauseFailureCleanup() {
        // Release the fake decoder before shutdown joins the real replay executor.
        codec_.open_gate();
        module_.stop();
        module_.shutdown();
    }
};

TEST(AudioReplayPauseFailure, MissingTerminalEventHasABoundedWait) {
    agentluo::EventBus events;
    auto audio = std::make_shared<PauseFailureAudio>();
    auto codec = std::make_shared<GatedPauseFailureCodec>();
    codec->open_gate();
    ReplayService replay(audio, std::make_shared<PauseFailureSync>(), codec, events);
    replay.play_message_audio("missing-terminal", "assistant_tts").get();
    ASSERT_TRUE(audio->wait_for_flushes(1, std::chrono::seconds(7)));
    EXPECT_EQ(replay.status().state, "idle");
    EXPECT_EQ(replay.status().stop_reason, "failed");
    EXPECT_NE(replay.status().last_error.find("timeout"), std::string::npos);
}

TEST(AudioReplayPauseFailure, PlaybackFailureWhilePausedAtDecodeEndCancelsWithoutResume) {
    agentluo::EventBus events;
    agentluo::ServiceRegistry services;
    agentluo::ModuleManager manager(events, services);
    auto audio = std::make_shared<PauseFailureAudio>();
    auto sync = std::make_shared<PauseFailureSync>();
    auto codec = std::make_shared<GatedPauseFailureCodec>();
    services.register_service<agentluo::IAudioService>(audio);
    services.register_service<agentluo::ISyncService>(sync);
    services.register_service<agentluo::IStreamingAudioDecoderService>(codec);
    agentluo::ModuleContext context(events, services, agentluo::ModuleConfig{}, manager.owner_dispatcher(),
                                    agentluo::RuntimePaths{});
    ReplayModule module;
    PauseFailureCleanup cleanup(*codec, module);
    module.init(context);
    module.start();
    auto replay = services.find<agentluo::IAudioReplayService>();
    ASSERT_TRUE(replay);
    auto decode_at_end = codec->reached_end();
    auto prepared = replay->play_message_audio("pause-failure", "assistant_tts");
    ASSERT_EQ(decode_at_end.wait_for(kTestDeadline), std::future_status::ready);
    decode_at_end.get();
    ASSERT_EQ(prepared.wait_for(kTestDeadline), std::future_status::ready);
    ASSERT_NO_THROW(prepared.get());

    replay->pause();
    ASSERT_EQ(replay->status().state, "paused");
    ASSERT_EQ(audio->flush_count(), 1u);
    // EventBus delivery is synchronous: failure is recorded before the decoder gate opens.
    events.publish(agentluo::AudioPlaybackStateEvent{replay->status().stream_id, agentluo::AudioPlaybackOutcome::Failed,
                                                      "gated playback failure"});
    codec->open_gate();

    EXPECT_TRUE(audio->wait_for_flushes(2)) << "paused replay ignored playback failure at decode end";
    EXPECT_EQ(replay->status().state, "idle");
    EXPECT_EQ(audio->flush_count(), 2u);
    EXPECT_EQ(replay->status().preempted_count, 0u);
    EXPECT_EQ(replay->status().last_error, "gated playback failure");
}
}
