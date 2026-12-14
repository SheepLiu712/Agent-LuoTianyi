/**
 * 依赖存储、聊天和音频模块，验证缓存配额、媒体保护、PCM 转换和后端行为。
 */
#include <agentluo/support/module_config.hpp>
#include <agentluo/contracts/audio_codec.hpp>
#include <agentluo/contracts/message.hpp>
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/audio.hpp>
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/chat.hpp>
#include <agentluo/contracts/sync.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <cstdint>
#include <future>
#include <span>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#include "mod_codec_ffmpeg/resample_budget.hpp"
#include "mod_audio/virtual_backend.hpp"
#include <agentluo/support/audio_format.hpp>
#include <agentluo/kernel/module_manager.hpp>
#include <agentluo/support/private_file.hpp>
#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <climits>
#include <cmath>
#include <cstdlib>
#include <filesystem>
#include <gtest/gtest.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <thread>
#include <unistd.h>
#if AGENTLUO_TEST_STORAGE
#include <agentluo/support/http_client.hpp>
#include <agentluo/support/storage_utils.hpp>
#include <cerrno>
#include <csignal>
#include <fcntl.h>
#include <sqlite3.h>
#include <sys/wait.h>
#endif

namespace {
using namespace agentluo;
using namespace std::chrono_literals;
TEST(VirtualPcmCache, RetainsLatestWholeFramesForSingleAndIncrementalWrites) {
    for (const int channels : {1, 2, 3, 5, 8})
        for (const std::size_t limit : {16u, 32u, 65536u, 131072u}) {
            SCOPED_TRACE("channels=" + std::to_string(channels) + " limit=" + std::to_string(limit));
            const std::size_t frame = channels * 2, capacity = limit / frame * frame;
            std::vector<std::byte> input(capacity + 3 * frame);
            for (std::size_t i = 0; i < input.size(); ++i)
                input[i] = std::byte(i % 251);
            const std::vector<std::byte> expected(input.end() - capacity, input.end());
            for (const bool chunked : {false, true}) {
                audio::detail::VirtualAudioBackend backend(Json{{"max_virtual_capture_bytes", limit}});
                if (chunked) {
                    for (std::size_t offset = 0; offset < input.size();) {
                        const auto block = std::max(frame, capacity / 2 / frame * frame);
                        const auto count = std::min(block, input.size() - offset);
                        backend.write(std::span(input).subspan(offset, count), 24000, channels);
                        EXPECT_EQ(backend.captured().size() % frame, 0u);
                        EXPECT_LE(backend.captured().size(), capacity);
                        offset += count;
                    }
                } else
                    backend.write(input, 24000, channels);
                backend.finish_stream();
                EXPECT_EQ(backend.captured(), expected);
                const auto wav = audio_format::parse(backend.captured_wav());
                EXPECT_EQ(wav.channels, channels);
                EXPECT_EQ(wav.sample_rate, 24000);
                EXPECT_EQ(wav.bits_per_sample, 16);
                EXPECT_EQ(wav.pcm, expected);
            }
        }
}
TEST(VirtualPcmCache, SourceFormatChangesKeepOutputFramesAndFlushSelectsNewFormat) {
    for (const int channels : {1, 2, 3, 5, 8}) {
        SCOPED_TRACE(channels);
        audio::detail::VirtualAudioBackend backend(Json{{"max_virtual_capture_bytes", 32}});
        std::vector<std::byte> expected(8 * channels * 2, std::byte{17});
        backend.write(expected, 24000, channels);
        // Change both input rate and channel count with pending resampler tails.
        audio::detail::PcmConverter converter;
        for (const auto [rate, source_channels] : {std::pair{48000, 2}, std::pair{16000, 5}, std::pair{8000, 1}}) {
            std::vector<std::byte> source(9 * source_channels * 2, std::byte{23});
            auto converted = converter.convert(source, rate, source_channels, 24000, channels);
            expected.insert(expected.end(), converted.begin(), converted.end());
            backend.write(source, rate, source_channels);
            EXPECT_EQ(backend.captured().size() % (channels * 2), 0u);
        }
        const auto tail = converter.finish();
        expected.insert(expected.end(), tail.begin(), tail.end());
        const auto capacity = 32 / (channels * 2) * (channels * 2);
        expected.erase(expected.begin(), expected.end() - capacity);
        backend.finish_stream();
        EXPECT_EQ(backend.captured(), expected);
        EXPECT_EQ(audio_format::parse(backend.captured_wav()).channels, channels);
        backend.flush_playback();
        const int next_channels = channels == 8 ? 3 : 8;
        backend.write(std::vector<std::byte>(next_channels * 2, std::byte{42}), 16000, next_channels);
        const auto wav = audio_format::parse(backend.captured_wav());
        EXPECT_EQ(wav.channels, next_channels);
        EXPECT_EQ(wav.sample_rate, 16000);
        EXPECT_EQ(wav.pcm.size(), next_channels * 2u);
    }
}
TEST(VirtualPcmCache, RejectedOrEmptyWritesDoNotPoisonExportAndZeroLimitStaysValid) {
    for (const std::size_t limit : {0u, 16u}) {
        audio::detail::VirtualAudioBackend backend(Json{{"max_virtual_capture_bytes", limit}});
        EXPECT_THROW(backend.write({}, 0, 0), std::invalid_argument);
        EXPECT_THROW(backend.write(std::vector<std::byte>(5), 24000, 3), std::invalid_argument);
        EXPECT_NO_THROW(audio_format::parse(backend.captured_wav()));
        backend.write({}, 16000, 5);
        backend.write(std::vector<std::byte>(6), 24000, 3);
        backend.finish_stream();
        const auto wav = audio_format::parse(backend.captured_wav());
        EXPECT_EQ(wav.channels, 3);
        EXPECT_EQ(wav.sample_rate, 24000);
        EXPECT_EQ(wav.pcm.size(), limit ? 6u : 0u);
    }
}
TEST(ResampleBudget, RejectsExtremeExpansionAndBoundsConversionAndDrainBlocks) {
    EXPECT_THROW(codec::ffmpeg::resample_estimate(codec::ffmpeg::kMaxAudioBytes, 8000, 1, 192000, 8), std::length_error);
    EXPECT_THROW(codec::ffmpeg::resample_estimate(codec::ffmpeg::kMaxAudioBytes + 1, 192000, 8, 8000, 1), std::length_error);
    EXPECT_EQ(codec::ffmpeg::resample_estimate(codec::ffmpeg::kMaxAudioBytes, 48000, 2, 48000, 2), codec::ffmpeg::kMaxAudioBytes);
    EXPECT_EQ(codec::ffmpeg::resample_estimate(32000, 16000, 1, 48000, 2), 192000u);
    EXPECT_LE(static_cast<std::size_t>(codec::ffmpeg::resample_block_frames(INT_MAX, 8, 0)) * 16, codec::ffmpeg::kResampleScratchBytes);
    EXPECT_EQ(codec::ffmpeg::resample_block_frames(INT_MAX, 8, codec::ffmpeg::kMaxAudioBytes), 1);
    EXPECT_EQ(codec::ffmpeg::resample_block_frames(INT_MAX, 8, codec::ffmpeg::kMaxAudioBytes - 16), 2);
    EXPECT_THROW(codec::ffmpeg::resample_block_frames(64, 8, codec::ffmpeg::kMaxAudioBytes + 1), std::length_error);
    constexpr std::size_t configured_budget = 256 * 1024;
    EXPECT_EQ(codec::ffmpeg::resample_block_frames(INT_MAX, 8, configured_budget, configured_budget), 1);
    EXPECT_EQ(codec::ffmpeg::resample_block_frames(INT_MAX, 8, configured_budget - 16, configured_budget), 2);
    EXPECT_THROW(codec::ffmpeg::resample_block_frames(64, 8, configured_budget + 1, configured_budget), std::length_error);
}
template <class P> bool eventually(P predicate, std::chrono::milliseconds timeout = 8000ms) {
    const auto end = std::chrono::steady_clock::now() + timeout;
    do {
        if (predicate())
            return true;
        std::this_thread::sleep_for(10ms);
    } while (std::chrono::steady_clock::now() < end);
    return predicate();
}
template <class T> T result(std::future<T> future) {
    if (future.wait_for(15s) != std::future_status::ready)
        throw std::runtime_error("future timeout");
    return future.get();
}
std::vector<std::byte> tone(int rate, int channels = 1) {
    std::vector<std::byte> bytes(static_cast<std::size_t>(rate) * channels * 2);
    for (int frame = 0; frame < rate; ++frame)
        for (int channel = 0; channel < channels; ++channel)
            audio_format::put(bytes,
                              (frame * channels + channel) * 2,
                              static_cast<std::uint16_t>(static_cast<std::int16_t>(
                                  10000 * std::sin(frame * 2 * 3.141592653589793 * 440 / rate))),
                              2);
    return bytes;
}
class AudioPlayback : public ::testing::Test {
  protected:
    EventBus events;
    ServiceRegistry services;
    ModuleManager manager{events, services, AGENTLUO_TEST_MODULE_DIR, agentluo::validate_contracts_abi};
    std::filesystem::path root;
    void SetUp() override {
        auto pattern = (std::filesystem::temp_directory_path() / "agentluo-storage-audio-XXXXXX").string();
        auto made = ::mkdtemp(pattern.data());
        ASSERT_NE(made, nullptr);
        root = made;
    }
    void TearDown() override {
        manager.unload_all();
        if (!root.empty() && root.parent_path() == std::filesystem::temp_directory_path() &&
            root.filename().string().starts_with("agentluo-storage-audio-"))
            std::filesystem::remove_all(root);
    }
};
TEST_F(AudioPlayback, CaptureOwnershipProtectsCallsAndRecordingInBothDirections) {
    ASSERT_TRUE(manager.load_module({"audio", {}, encode_module_config({{"backend", "virtual"}})}));
    auto audio = services.find<IAudioService>();
    ASSERT_TRUE(audio);
    std::size_t received{};
    const auto pcm = tone(16000);
    auto call = [&](std::span<const std::byte> data) { received += data.size(); };
    ASSERT_TRUE(audio->try_start_capture("call", 16000, 1, call));
    EXPECT_THROW(audio->start_recording(), std::runtime_error);
    EXPECT_FALSE(audio->try_start_capture("probe", 16000, 1, call));
    audio->stop_capture_for_owner("probe");
    EXPECT_TRUE(audio->stop_recording().empty());
    audio->inject_input_pcm(pcm, 16000);
    EXPECT_EQ(received, pcm.size());
    audio->stop_capture_for_owner("call");
    audio->start_recording();
    EXPECT_FALSE(audio->try_start_capture("call", 16000, 1, call));
    audio->stop_capture_for_owner("call");
    audio->inject_input_pcm(pcm, 16000);
    EXPECT_EQ(audio->stop_recording(), pcm);
    EXPECT_EQ(received, pcm.size());
}

TEST_F(AudioPlayback, ExactAndPrefixCancellationPreserveOtherPlaybackAndCompletion) {
    ASSERT_TRUE(manager.load_module({"audio", {}, encode_module_config({{"backend", "virtual"}})}));
    auto audio = services.find<IAudioService>();
    ASSERT_TRUE(audio);
    std::atomic<int> cancelled{}, completed{};
    auto states = events.subscribe<AudioPlaybackStateEvent>([&](const auto& event) {
        if (event.outcome == AudioPlaybackOutcome::Cancelled) {
            EXPECT_TRUE(event.stream_id == "call:1" || event.stream_id.starts_with("chat:"));
            ++cancelled;
        } else {
            EXPECT_EQ(event.outcome, AudioPlaybackOutcome::Completed);
            EXPECT_EQ(event.stream_id, "call:10");
            ++completed;
        }
    });
    const auto pcm = tone(16000);
    audio->play_pcm_stream_chunk("call:1", pcm, 16000, 1, false);
    ASSERT_TRUE(eventually([&] { return !audio->captured_playback_bytes().empty(); }));
    audio->play_pcm_stream_chunk("chat:a", pcm, 16000, 1, true);
    audio->play_pcm_stream_chunk("call:1", {}, 16000, 1, true);
    audio->play_pcm_stream_chunk("chat:b", pcm, 16000, 1, true);
    const std::vector<std::byte> expected(320, std::byte{42});
    audio->play_pcm_stream_chunk("call:10", expected, 16000, 1, true);
    audio->cancel_playback_stream("chat:");
    EXPECT_EQ(cancelled, 2);
    EXPECT_EQ(audio->flush_count(), 0u);
    audio->cancel_playback_stream("call:1");
    ASSERT_TRUE(eventually([&] { return completed == 1; }));
    EXPECT_EQ(cancelled, 3);
    EXPECT_EQ(completed, 1);
    EXPECT_EQ(audio->captured_playback_bytes(), expected);
    audio->play_pcm_stream_chunk("chat:c", pcm, 16000, 1, false);
    audio->play_pcm_stream_chunk("chat:d", pcm, 16000, 1, true);
    audio->flush_playback();
    EXPECT_EQ(cancelled, 5);
    EXPECT_EQ(completed, 1);
}

TEST_F(AudioPlayback, DeviceOpenFailureTerminatesOnlyTheFailedStream) {
    ASSERT_TRUE(manager.load_module({"audio", {}, encode_module_config({{"backend", "alsa"},
        {"playback_device", "agentluo_missing_test_device"}})}));
    auto audio = services.find<IAudioService>();
    ASSERT_TRUE(audio);
    std::promise<AudioPlaybackStateEvent> terminal;
    auto result = terminal.get_future();
    auto subscription = events.subscribe<AudioPlaybackStateEvent>([&](const auto& event) { terminal.set_value(event); });
    audio->play_pcm_stream_chunk("test:device", tone(16000), 16000, 1, true);
    ASSERT_EQ(result.wait_for(2s), std::future_status::ready);
    auto failure = result.get();
    EXPECT_EQ(failure.stream_id, "test:device");
    EXPECT_EQ(failure.outcome, AudioPlaybackOutcome::Failed);
    EXPECT_FALSE(failure.error_message.empty());
}

TEST_F(AudioPlayback, PcmWavCaptureResamplingLipSyncAndDynamicCodec) {
    ASSERT_TRUE(manager.load_module({"audio", {}, agentluo::encode_module_config({{"backend", "virtual"}})})) << manager.last_error();
    auto audio = services.find<IAudioService>();
    ASSERT_TRUE(audio);
    EXPECT_FALSE(services.find<IAudioCodecService>());
    for (const auto rate : {16000, 24000, 48000}) {
        audio->start_recording(rate);
        audio->inject_input_pcm(tone(48000), 48000);
        EXPECT_EQ(audio->stop_recording().size(), static_cast<std::size_t>(rate) * 2);
    }
    std::atomic<int> frames{}, completed{};
    auto lips = events.subscribe<LipSyncFrameEvent>([&](const auto& frame) {
        if (frame.rms > 0)
            ++frames;
        EXPECT_FLOAT_EQ(frame.rms, frame.mouth_open);
    });
    auto completion = events.subscribe<AudioPlaybackStateEvent>([&](const auto& event) {
        if (event.outcome == AudioPlaybackOutcome::Completed)
            ++completed;
    });
    audio->play_wav_bytes(audio_format::wav(tone(24000), 24000, 1));
    ASSERT_TRUE(eventually([&] {
        return completed == 1;
    }));
    EXPECT_GE(frames.load(), 59);
    EXPECT_LE(frames.load(), 62);
    EXPECT_EQ(audio->captured_playback_bytes(), tone(24000));
    // 保留的虚拟输出格式强制进行立体声 48k -> 单声道 24k 转换。
    audio->play_pcm(tone(48000, 2), 48000, 2);
    ASSERT_TRUE(eventually([&] {
        return completed == 2;
    }));
    EXPECT_EQ(audio->captured_playback_bytes().size(), 96000u);
#if AGENTLUO_TEST_HAS_CODEC
    ASSERT_TRUE(manager.load_module({"codec_ffmpeg"})) << manager.last_error();
    auto codec = services.find<IAudioCodecService>();
    ASSERT_TRUE(codec);
    const auto encoded = codec->encode_pcm_to_m4a(tone(16000), 16000);
    EXPECT_EQ(encoded.duration_ms, 1000);
    ASSERT_FALSE(encoded.bytes.empty());
    const auto path = root / "encoded.m4a";
    private_file::write(path, {reinterpret_cast<const char*>(encoded.bytes.data()), encoded.bytes.size()});
    auto decoded = codec->decode_file_to_pcm(path.string());
    EXPECT_EQ(decoded.sample_rate, 44100);
    EXPECT_EQ(decoded.channels, 1);
    EXPECT_NEAR(decoded.duration_sec, 1.0, .1);
    decoded = codec->decode_file_to_pcm(path.string(), 24000, 2);
    EXPECT_EQ(decoded.sample_rate, 24000);
    EXPECT_EQ(decoded.channels, 2);
    EXPECT_FALSE(decoded.pcm_s16le.empty());
    EXPECT_NEAR(codec->resample_pcm(tone(16000), 16000, 1, 48000, 2).size(), 192000u, 8u);
    codec.reset();
    ASSERT_TRUE(manager.unload_module("codec_ffmpeg")) << manager.last_error();
    EXPECT_FALSE(services.find<IAudioCodecService>());
#endif
}

#if AGENTLUO_TEST_HAS_CODEC
TEST_F(AudioPlayback, ResampleRejectsOversizeBeforeLargeAllocation) {
    ASSERT_TRUE(manager.load_module({"codec_ffmpeg"})) << manager.last_error();
    auto codec_service = services.find<IAudioCodecService>();
    ASSERT_TRUE(codec_service);
    const auto child = ::fork();
    ASSERT_GE(child, 0);
    if (child == 0) {
        try {
            std::vector<std::byte> pcm(codec::ffmpeg::kMaxAudioBytes);
            struct rlimit limit{};
            if (::getrlimit(RLIMIT_AS, &limit) != 0)
                ::_exit(10);
            limit.rlim_cur = std::min(limit.rlim_cur, static_cast<rlim_t>(1024) * 1024 * 1024);
            if (::setrlimit(RLIMIT_AS, &limit) != 0)
                ::_exit(11);
            codec_service->resample_pcm(pcm, 8000, 1, 192000, 8);
            ::_exit(1);
        } catch (const std::length_error&) {
            ::_exit(0);
        } catch (const std::bad_alloc&) {
            ::_exit(2);
        } catch (...) {
            ::_exit(3);
        }
    }
    int status{};
    pid_t waited;
    do {
        waited = ::waitpid(child, &status, 0);
    } while (waited < 0 && errno == EINTR);
    ASSERT_EQ(waited, child);
    ASSERT_TRUE(WIFEXITED(status));
    EXPECT_EQ(WEXITSTATUS(status), 0);
}
TEST_F(AudioPlayback, ResampleChunkingDrainsTailAndPreservesBoundaryFormats) {
    ASSERT_TRUE(manager.load_module({"codec_ffmpeg", {}, agentluo::encode_module_config({{"max_resample_bytes", 4 * 1024 * 1024}, {"max_codec_bytes", 10 * 1024 * 1024}})}))
        << manager.last_error();
    auto codec_service = services.find<IAudioCodecService>();
    ASSERT_TRUE(codec_service);
    const auto pcm = tone(8000);
    const auto output = codec_service->resample_pcm(pcm, 8000, 1, 192000, 8);
    EXPECT_EQ(output.size(), 192000u * 16);
    EXPECT_TRUE(codec_service->resample_pcm({}, 8000, 1, 192000, 8).empty());
    EXPECT_EQ(codec_service->resample_pcm(pcm, 8000, 1, 8000, 1), pcm);
    const auto downsampled = codec_service->resample_pcm(tone(192000, 8), 192000, 8, 8000, 1);
    EXPECT_NEAR(downsampled.size(), 16000u, 4u);
}
TEST_F(AudioPlayback, ResampleAcceptsExactlyFullBudgetIncludingDrain) {
    constexpr std::size_t output_budget = 256 * 1024;
    ASSERT_TRUE(manager.load_module({"codec_ffmpeg", {}, agentluo::encode_module_config({{"max_resample_bytes", output_budget}})}))
        << manager.last_error();
    auto codec_service = services.find<IAudioCodecService>();
    ASSERT_TRUE(codec_service);
    std::vector<std::byte> pcm(output_budget / 2);
    EXPECT_EQ(codec_service->resample_pcm(pcm, 8000, 1, 16000, 1).size(), output_budget);
    pcm.resize(pcm.size() + 2); // 多一帧输入产生两帧输出，必须超出同一实际预算。
    EXPECT_THROW(codec_service->resample_pcm(pcm, 8000, 1, 16000, 1), std::length_error);
}
#endif

#if AGENTLUO_TEST_STORAGE
class StorageAudio : public AudioPlayback {
  protected:
    std::string url;
    pid_t child{-1};
    std::shared_ptr<IAuthService> auth;
    std::shared_ptr<ISyncService> sync;
    Json control(const std::string& name, Json body = Json::object()) {
        return http::request("POST", url + "/__mock/" + name, body).checked();
    }
    void SetUp() override {
        AudioPlayback::SetUp();
        if (HasFatalFailure())
            return;
        const auto ready = (root / "ready").string();
        child = ::fork();
        ASSERT_GE(child, 0);
        if (child == 0) {
            const auto log = ::open((root / "mock.log").c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0600);
            if (log >= 0) {
                ::dup2(log, STDOUT_FILENO);
                ::dup2(log, STDERR_FILENO);
                ::close(log);
            }
            ::execl(AGENTLUO_TEST_PYTHON,
                    AGENTLUO_TEST_PYTHON,
                    AGENTLUO_TEST_MOCK,
                    "--host",
                    "127.0.0.1",
                    "--port",
                    "0",
                    "--ready-file",
                    ready.c_str(),
                    static_cast<char*>(nullptr));
            ::_exit(127);
        }
        ASSERT_TRUE(eventually([&] {
            return std::filesystem::exists(ready);
        }));
        url = "http://127.0.0.1:" + storage::read(ready);
        RuntimePaths paths;
        paths.data_dir = (root / "data").string();
        paths.cache_dir = (root / "cache").string();
        paths.config_dir = (root / "config").string();
        manager.set_runtime_paths(paths);
        ASSERT_TRUE(manager.load_module({"auth", {}, agentluo::encode_module_config({{"server_url", url}, {"timeout_ms", 2000}})}))
            << manager.last_error();
        auth = services.find<IAuthService>();
        ASSERT_TRUE(auth);
        result(auth->login(auth->server_url(), "dev", "password"));
        EXPECT_TRUE(std::filesystem::exists(root / "data/credentials.enc"));
    }
    void TearDown() override {
        sync.reset();
        auth.reset();
        manager.unload_all();
        if (child > 0) {
            ::kill(child, SIGTERM);
            int status{};
            while (::waitpid(child, &status, 0) < 0 && errno == EINTR) {
            }
            child = -1;
        }
        AudioPlayback::TearDown();
    }
};
TEST_F(StorageAudio, MemoryBackendChatCoverageRingPendingAndProtectedMedia) {
    ASSERT_TRUE(
        manager.load_module({"sync_memory", {}, agentluo::encode_module_config({{"max_messages", 4}, {"max_media_mib", 1}, {"timeout_ms", 2000}})}))
        << manager.last_error();
    sync = services.find<ISyncService>();
    ASSERT_TRUE(sync);
    auto state = result(sync->synchronize());
    const auto epoch = state.at("history_epoch").get<std::string>();
    ASSERT_TRUE(manager.load_module({"chat_ws", {}, agentluo::encode_module_config({{"ack_timeout_ms", 300}})})) << manager.last_error();
    auto chat = services.find<IChatService>();
    ASSERT_TRUE(chat);
    ASSERT_TRUE(eventually([&] {
        return chat->chat_ready();
    }));
    std::atomic<int> incoming{};
    auto sub = events.subscribe<ChatMessageReceivedEvent>([&](const auto& event) {
        if (event.message.chat_index > 0)
            ++incoming;
    });
    auto ack = result(chat->send_text("memory backend"));
    ASSERT_TRUE(ack.at("ok"));
    const auto uuid = ack.at("message_uuid").get<std::string>();
    ASSERT_TRUE(eventually([&] {
        auto items = result(sync->cached_history(0, 4));
        return std::any_of(items.begin(), items.end(), [&](const auto& item) {
            return item.uuid == uuid;
        });
    }));
    ASSERT_TRUE(eventually([&] {
        return incoming > 0;
    }));
    chat.reset();
    ASSERT_TRUE(manager.unload_module("chat_ws"));
    for (const auto& pending : result(sync->list_pending()))
        result(sync->remove_pending(pending.request_id));
    auto seeded = control("seed_history", {{"username", "dev"}, {"count", 12}, {"sparse", true}});
    state = result(sync->synchronize());
    auto page = result(sync->fetch_page(state.at("latest_index"), 4));
    ASSERT_EQ(page.items.size(), 4u);
    EXPECT_TRUE(page.covered_range.at("complete"));
    const auto before = http::request("GET", url + "/__mock/health").checked().at("requests").value("/history", 0);
    EXPECT_EQ(result(sync->fetch_page(state.at("latest_index"), 4)).items.size(), 4u);
    EXPECT_EQ(http::request("GET", url + "/__mock/health").checked().at("requests").value("/history", 0), before);
    for (int n = 1; n <= 8; ++n) {
        ChatMessageItem item;
        item.uuid = "ring-" + std::to_string(n);
        item.chat_index = 1000 + n;
        item.role = "assistant";
        result(sync->apply_committed_message(state.at("history_epoch"), 1008, item));
    }
    EXPECT_EQ(result(sync->cached_history(0, 99)).size(), 4u);
    // 获取环形缓存之外的旧页时必须返回结果，即使该页
    // 在结果构造后立即被更新的缓存消息替换。
    const auto old_window = result(sync->fetch_page(seeded.at("latest_index"), 99));
    ASSERT_EQ(old_window.items.size(), 4u);
    EXPECT_TRUE(old_window.covered_range.at("complete"));
    const auto& seeded_items = seeded.at("items");
    for (std::size_t index = 0; index < old_window.items.size(); ++index) {
        const auto& expected = seeded_items.at(seeded_items.size() - old_window.items.size() + index);
        EXPECT_EQ(old_window.items[index].chat_index, expected.at("index").get<std::int64_t>());
        EXPECT_EQ(old_window.items[index].uuid, expected.at("uuid").get<std::string>());
    }
    const auto refetched = http::request("GET", url + "/__mock/health").checked().at("requests").value("/history", 0);
    EXPECT_EQ(result(sync->fetch_page(seeded.at("latest_index"), 4)).items.size(), 4u);
    EXPECT_EQ(http::request("GET", url + "/__mock/health").checked().at("requests").value("/history", 0), refetched);
    PendingRequest request{"unconfirmed", state.at("history_epoch"), {{"type", "user_text"}}, nullptr};
    result(sync->put_pending(request));
    result(sync->put_pending(request));
    EXPECT_EQ(result(sync->list_pending()).size(), 1u);
    result(sync->put_pending({"confirmed", state.at("history_epoch"), {{"type", "user_text"}}, nullptr}));
    result(sync->confirm_pending("confirmed", {{"ok", true}}));
    EXPECT_EQ(result(sync->list_pending()).back().receipt.at("ok"), Json(true));
    result(sync->remove_pending("confirmed"));
    control("seed_media", {{"uuid", "remote-memory"}, {"data", "AAECAw=="}, {"mime", "audio/wav"}});
    auto remote = result(sync->fetch_media_if_needed("remote-memory", "user_audio"));
    ASSERT_FALSE(remote.empty());
    EXPECT_EQ(storage::read(remote), std::string("\0\1\2\3", 4));
    const auto protected_before = result(sync->cache_stats()).assistant_tts.files;
    auto tts = result(sync->store_media("ring-8", "assistant_tts", std::vector<std::byte>(700000), "wav"));
    ASSERT_FALSE(tts.empty());
    EXPECT_TRUE(result(sync->store_media("evict", "image", std::vector<std::byte>(700000), "png")).empty());
    result(sync->set_cache_quota_mib(0));
    result(sync->prune_cache("all"));
    EXPECT_TRUE(std::filesystem::exists(tts));
    EXPECT_EQ(result(sync->cache_stats()).assistant_tts.files, protected_before + 1);
    control("trigger_epoch_reset");
    result(sync->synchronize());
    const auto stale = result(sync->list_pending());
    ASSERT_EQ(stale.size(), 1u);
    EXPECT_EQ(stale.front().receipt.at("status"), "stale_epoch");
    EXPECT_TRUE(stale.front().body.is_null());
    EXPECT_TRUE(std::filesystem::exists(tts));
    EXPECT_TRUE(result(sync->get_media_path("ring-8", "assistant_tts")).empty());
    (void)epoch;
    (void)seeded;
}
TEST_F(StorageAudio, SqliteTotalQuotaUsesMediaLruBeforeHistory) {
    ASSERT_TRUE(manager.load_module({"sync_sqlite", {}, agentluo::encode_module_config({{"limit_mib", 1}})})) << manager.last_error();
    sync = services.find<ISyncService>();
    ASSERT_TRUE(sync);
    result(sync->synchronize());
    const auto tts = result(sync->store_media("protected", "assistant_tts", std::vector<std::byte>(256), "wav"));
    const auto a = result(sync->store_media("first", "image", std::vector<std::byte>(350000), "png"));
    const auto b = result(sync->store_media("second", "user_audio", std::vector<std::byte>(350000), "m4a"));
    ASSERT_FALSE(a.empty());
    ASSERT_FALSE(b.empty());
    EXPECT_EQ(result(sync->get_media_path("first", "image")), a);
    const auto c = result(sync->store_media("third", "image", std::vector<std::byte>(350000), "png"));
    ASSERT_FALSE(c.empty());
    EXPECT_TRUE(std::filesystem::exists(a));
    EXPECT_FALSE(std::filesystem::exists(b));
    EXPECT_TRUE(std::filesystem::exists(tts));
    EXPECT_LE(result(sync->cache_stats()).total_bytes, 1048576u);
}
TEST_F(StorageAudio, SqliteCountsDatabaseWalAndShmAndTrimsHistoryAfterMedia) {
    ASSERT_TRUE(manager.load_module({"sync_sqlite", {}, agentluo::encode_module_config({{"limit_mib", 64},
                                     {"history_retention_count", 1},
                                     {"max_history_messages", 16},
                                     {"max_history_bytes", 2 * 1024 * 1024},
                                     {"history_prune_batch", 2}})}))
        << manager.last_error();
    sync = services.find<ISyncService>();
    ASSERT_TRUE(sync);
    const auto state = result(sync->synchronize());
    const auto epoch = state.at("history_epoch").get<std::string>();
    result(sync->put_pending({"pending-protected", epoch,
                              {{"type", "user_text"}, {"payload", {{"message_uuid", "quota-1"}}}}, nullptr}));
    for (int n = 1; n <= 8; ++n) {
        ChatMessageItem item;
        item.uuid = "quota-" + std::to_string(n);
        item.chat_index = n;
        item.role = "assistant";
        item.text = std::string(100000, 'x');
        result(sync->apply_committed_message(epoch, 8, item));
    }
    // 保留数量是总配额收缩时的下限，不能在尚未存入 TTS 前提前删掉历史。
    EXPECT_EQ(result(sync->cached_history(0, 99)).size(), 8u);
    const auto tts = result(sync->store_media("quota-2", "assistant_tts", std::vector<std::byte>(256), "wav"));
    const auto image = result(sync->store_media("quota-image", "image", std::vector<std::byte>(200000), "png"));
    ASSERT_FALSE(image.empty());
    auto stats = result(sync->cache_stats());
    std::uint64_t expected{};
    std::filesystem::path database;
    for (const auto& entry : std::filesystem::recursive_directory_iterator(root / "data"))
        if (entry.path().filename() == "cache.db")
            database = entry.path();
    ASSERT_FALSE(database.empty());
    for (const auto& suffix : {"", "-wal", "-shm"}) {
        std::error_code error;
        const auto size = std::filesystem::file_size(database.string() + suffix, error);
        if (!error)
            expected += size;
    }
    EXPECT_EQ(stats.database_bytes, expected);
    EXPECT_GT(stats.database_bytes, 0u);
    EXPECT_EQ(stats.total_bytes, stats.database_bytes + stats.image.bytes + stats.assistant_tts.bytes);
    result(sync->set_cache_quota_mib(0));
    stats = result(sync->cache_stats());
    EXPECT_FALSE(std::filesystem::exists(image));
    EXPECT_TRUE(std::filesystem::exists(tts));
    EXPECT_EQ(stats.assistant_tts.files, 1u);
    EXPECT_EQ(stats.image.files, 0u);
    EXPECT_GT(stats.total_bytes, 0u);
    const auto history = result(sync->cached_history(0, 99));
    EXPECT_LT(history.size(), 8u);
    EXPECT_TRUE(std::any_of(history.begin(), history.end(), [](const auto& item) {
        return item.uuid == "quota-1";
    }));
    EXPECT_TRUE(std::any_of(history.begin(), history.end(), [](const auto& item) {
        return item.uuid == "quota-2";
    }));
    EXPECT_EQ(result(sync->list_pending()).size(), 1u);
    EXPECT_TRUE(result(sync->list_pending()).front().receipt.is_null());
}
#endif
}
