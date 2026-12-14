/**
 * 依赖诊断、回放和本地 UX 模块，验证状态机、脱敏、命令队列与卸载生命周期。
 */
#include <agentluo/support/module_config.hpp>
#include <agentluo/contracts/live2d.hpp>
#include <agentluo/contracts/audio_replay.hpp>
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/audio.hpp>
#include <agentluo/contracts/audio_codec.hpp>
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/call.hpp>
#include <agentluo/contracts/chat.hpp>
#include <agentluo/contracts/diagnostics.hpp>
#include <agentluo/contracts/local_ux.hpp>
#include <agentluo/contracts/sync.hpp>
#include <agentluo/contracts/system.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <stdexcept>
#include <string>
#include <utility>
#include "mod_diagnostics/log_ring.hpp"
#include <agentluo/support/audio_format.hpp>
#include <agentluo/support/http_client.hpp>
#include <agentluo/kernel/module_manager.hpp>
#include "kernel_control_fixture.hpp"
#include <agentluo/support/storage_utils.hpp>
#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <csignal>
#include <dlfcn.h>
#include <fcntl.h>
#include <filesystem>
#include <future>
#include <gtest/gtest.h>
#include <iostream>
#include <memory>
#include <netinet/in.h>
#include <sstream>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <thread>
#include <unistd.h>
#include <vector>

namespace {
using namespace agentluo;
using namespace std::chrono_literals;
TEST(LocalUxDiagnosticsLogBudget, ByteBoundEvictsOldestAndKeepsEscapedNdjsonLegal) {
    auto pattern = (std::filesystem::temp_directory_path() / "agentluo-log-budget-XXXXXX").string();
    ASSERT_NE(::mkdtemp(pattern.data()), nullptr);
    const auto path = std::filesystem::path(pattern) / "logs.ndjson";
    agentluo::diagnostics_detail::RedactedLogRing logs;
    logs.record("info", "test", "oldest-row-marker");
    for (std::size_t index = 0; index < agentluo::diagnostics_detail::kMaxLogRows + 10; ++index)
        logs.record("info", "test", std::string(agentluo::diagnostics_detail::kMaxLogFieldBytes, '\n'));
    logs.record("info", "test", Json{{"token", "private-value" + std::string(20000, 'x')}}.dump());
    logs.record("info", "test", "prefix \"Bearer private-value");
    logs.record("info", "test", std::string(agentluo::diagnostics_detail::kMaxLogRedactionInputBytes + 1, 'x') + "Bearer private-value");
    // UTF-8 字节边界处截断后，替代转义仍必须能被 NDJSON 消费方解析。
    logs.record("info", "test", std::string(agentluo::diagnostics_detail::kMaxLogFieldBytes - 1, 'x') + "中文");
    logs.export_to(path.string());
    const auto exported = storage::read(path);
    EXPECT_LE(exported.size(), agentluo::diagnostics_detail::kMaxLogRingBytes);
    EXPECT_EQ(exported.find("oldest-row-marker"), std::string::npos);
    EXPECT_EQ(exported.find("private-value"), std::string::npos);
    EXPECT_NE(exported.find("[REDACTED]"), std::string::npos);
    std::istringstream lines(exported);
    std::string line;
    std::size_t row_count = 0;
    std::string last_message;
    while (std::getline(lines, line)) {
        const auto row = Json::parse(line);
        ASSERT_TRUE(row.is_object());
        EXPECT_LE(row.at("level").get<std::string>().size(), 32u);
        EXPECT_LE(row.at("module").get<std::string>().size(), 128u);
        last_message = row.at("message").get<std::string>();
        EXPECT_LE(last_message.size(), agentluo::diagnostics_detail::kMaxLogFieldBytes);
        ++row_count;
    }
    EXPECT_EQ(last_message, std::string(agentluo::diagnostics_detail::kMaxLogFieldBytes - 1, 'x'));
    EXPECT_LT(row_count, agentluo::diagnostics_detail::kMaxLogRows);
    struct stat file_status{};
    ASSERT_EQ(::stat(path.c_str(), &file_status), 0);
    EXPECT_EQ(file_status.st_mode & 0777, 0600);
    std::filesystem::remove(path);
    std::filesystem::remove(std::filesystem::path(pattern));
}
template <class P> bool eventually(P p, std::chrono::milliseconds timeout = 8000ms) {
    auto end = std::chrono::steady_clock::now() + timeout;
    do {
        if (p())
            return true;
        std::this_thread::sleep_for(10ms);
    } while (std::chrono::steady_clock::now() < end);
    return p();
}
template <class T> T result(std::future<T> f) {
    if (f.wait_for(15s) != std::future_status::ready)
        throw std::runtime_error("future timeout");
    return f.get();
}
std::vector<std::byte> sine() {
    std::vector<std::byte> b(32000);
    for (std::size_t i = 0; i < 16000; ++i) {
        auto s = static_cast<std::int16_t>(10000 * std::sin(i * 2 * 3.141592653589793 * 440 / 16000));
        audio_format::put(b, i * 2, static_cast<std::uint16_t>(s), 2);
    }
    return b;
}
class LocalUxDiagnostics : public ::testing::Test {
  protected:
    std::filesystem::path root;
    std::string url;
    pid_t child{-1};
    EventBus bus;
    ServiceRegistry services;
    ModuleManager manager{bus, services, AGENTLUO_TEST_MODULE_DIR, agentluo::validate_contracts_abi};
    test::KernelControlFixture control_host{manager, services};
    std::shared_ptr<IAuthService> auth;
    std::shared_ptr<ISyncService> sync;
    std::shared_ptr<IAudioService> audio;
    std::shared_ptr<IChatService> chat;
    std::shared_ptr<IAudioReplayService> replay;
    std::shared_ptr<ILocalUxService> ux;
    std::shared_ptr<IDiagnosticsService> diag;
    Json ux_config() {
        return {{"data_dir", (root / "ux").string()}};
    }
    template <class T> T pump(std::future<T> f) {
        auto until = std::chrono::steady_clock::now() + 15s;
        while (f.wait_for(0ms) != std::future_status::ready) {
            if (std::chrono::steady_clock::now() > until)
                throw std::runtime_error("command timeout");
            manager.tick_all(.001);
            std::this_thread::sleep_for(2ms);
        }
        return f.get();
    }
    CommandResult command(std::string line) {
        return pump(diag->execute_command(std::move(line)));
    }
    void expect_unmapped(const std::string& id) {
        manager.tick_all(.001);
        manager.tick_all(.001);
        auto path = (std::filesystem::path(AGENTLUO_TEST_MODULE_DIR) / ("libmod_" + id + ".so")).string();
        auto h = ::dlopen(path.c_str(), RTLD_NOW | RTLD_NOLOAD);
        EXPECT_EQ(h, nullptr) << id;
        if (h)
            ::dlclose(h);
    }
    void start_chat() {
        ASSERT_TRUE(manager.load_module({"chat_ws", {}, agentluo::encode_module_config({{"ack_timeout_ms", 300}})})) << manager.last_error();
        chat = services.find<IChatService>();
        ASSERT_TRUE(chat);
        ASSERT_TRUE(eventually([&] {
            return chat->chat_ready();
        }));
    }
    std::string store_m4a() {
        auto e = services.find<IAudioCodecService>()->encode_pcm_to_m4a(sine(), 16000, 1);
        EXPECT_EQ(e.duration_ms, 1000);
        EXPECT_GT(e.bytes.size(), 1000);
        auto path = result(sync->store_media("real-1s", "user_audio", std::move(e.bytes), ".m4a"));
        EXPECT_FALSE(path.empty());
        return path;
    }
    void SetUp() override {
        auto pattern = (std::filesystem::temp_directory_path() / "agentluo-localuxdiagnostics-XXXXXX").string();
        auto made = ::mkdtemp(pattern.data());
        ASSERT_NE(made, nullptr);
        root = made;
        auto ready = (root / "ready").string();
        child = ::fork();
        ASSERT_GE(child, 0);
        if (child == 0) {
            auto log = ::open((root / "mock.log").c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0600);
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
            int status{};
            if (::waitpid(child, &status, WNOHANG) == child) {
                child = -1;
                return true;
            }
            return std::filesystem::exists(ready);
        }));
        ASSERT_GT(child, 0) << storage::read(root / "mock.log");
        ASSERT_TRUE(std::filesystem::exists(ready));
        url = "http://127.0.0.1:" + storage::read(ready);
        ASSERT_TRUE(manager.load_module({"auth", {}, agentluo::encode_module_config({{"server_url", url}, {"data_dir", (root / "auth").string()}, {"timeout_ms", 2000}})}))
            << manager.last_error();
        auth = services.find<IAuthService>();
        ASSERT_TRUE(auth);
        result(auth->login(auth->server_url(), "dev", "password"));
        ASSERT_TRUE(
            manager.load_module({"sync_sqlite", {}, agentluo::encode_module_config({{"data_dir", (root / "cache").string()}, {"timeout_ms", 2000}})}))
            << manager.last_error();
        sync = services.find<ISyncService>();
        ASSERT_TRUE(sync);
        result(sync->synchronize());
        ASSERT_TRUE(manager.load_module({"codec_ffmpeg"})) << manager.last_error();
        ASSERT_TRUE(manager.load_module({"audio", {}, agentluo::encode_module_config({{"backend", "virtual"}})})) << manager.last_error();
        audio = services.find<IAudioService>();
        ASSERT_TRUE(audio);
        ASSERT_TRUE(manager.load_module({"audio_replay"})) << manager.last_error();
        replay = services.find<IAudioReplayService>();
        ASSERT_TRUE(replay);
        ASSERT_TRUE(manager.load_module({"local_ux", {}, agentluo::encode_module_config(ux_config())})) << manager.last_error();
        ux = services.find<ILocalUxService>();
        ASSERT_TRUE(ux);
        storage::atomic_write(root / "profile.json",
                              Json{{"modules", Json::array({{{"id", "local_ux"}, {"config", ux_config()}}})}}.dump());
        ASSERT_TRUE(manager.load_module({"diagnostics", {}, agentluo::encode_module_config({{"timeout_ms", 1000}, {"profile_path", (root / "profile.json").string()}})}))
            << manager.last_error();
        diag = services.find<IDiagnosticsService>();
        ASSERT_TRUE(diag);
    }
    void TearDown() override {
        diag.reset();
        ux.reset();
        replay.reset();
        chat.reset();
        audio.reset();
        sync.reset();
        auth.reset();
        manager.unload_all();
        manager.tick_all(.001);
        if (child > 0) {
            ::kill(child, SIGTERM);
            int status{};
            while (::waitpid(child, &status, 0) < 0 && errno == EINTR) {
            }
            child = -1;
        }
        if (HasFailure() && !root.empty() && std::filesystem::exists(root / "mock.log"))
            std::cerr << storage::read(root / "mock.log");
        if (!root.empty() && root.parent_path() == std::filesystem::temp_directory_path() &&
            root.filename().string().starts_with("agentluo-localuxdiagnostics-"))
            std::filesystem::remove_all(root);
    }
};

TEST_F(LocalUxDiagnostics, ReplayIgnoresForeignFailuresAndExternalFlushCancelsImmediately) {
    store_m4a();
    result(replay->play_message_audio("real-1s", "user_audio"));
    const auto id = replay->status().stream_id;
    ASSERT_TRUE(id.starts_with("replay:"));
    bus.publish(SystemAlertEvent{"error", "AUDIO_PLAYBACK", "unrelated failure"});
    bus.publish(AudioPlaybackStateEvent{"call:1", AudioPlaybackOutcome::Failed, "call failure"});
    bus.publish(AudioPlaybackStateEvent{id + "garbage", AudioPlaybackOutcome::Completed, {}});
    ASSERT_TRUE(eventually([&] { return replay->status().progress_ms > 20; }));
    EXPECT_EQ(replay->status().state, "playing");
    audio->flush_playback();
    const auto status = replay->status();
    EXPECT_EQ(status.state, "idle");
    EXPECT_EQ(status.stop_reason, "cancelled");
    EXPECT_TRUE(status.last_error.empty());
    EXPECT_EQ(status.stream_id, id);
    result(replay->play_message_audio("real-1s", "user_audio"));
    replay->pause();
    auth->logout();
    ASSERT_TRUE(eventually([&] { return replay->status().state == "idle"; }));
    EXPECT_EQ(replay->status().stop_reason, "identity_changed");
    EXPECT_EQ(replay->status().preempted_count, 1u);
}

TEST_F(LocalUxDiagnostics, RealM4aDecodeControlsAndImmediateCallPreemption) {
    store_m4a();
    result(replay->play_message_audio("real-1s", "user_audio"));
    ASSERT_TRUE(eventually([&] {
        return audio->captured_playback_bytes().size() > 5000;
    }));
    auto st = replay->status();
    EXPECT_EQ(st.message_uuid, "real-1s");
    EXPECT_EQ(st.state, "playing");
    EXPECT_GE(st.duration_ms, 950);
    EXPECT_LE(st.duration_ms, 1100);
    replay->pause();
    EXPECT_EQ(replay->status().state, "paused");
    std::this_thread::sleep_for(40ms);
    auto position = replay->status().progress_ms;
    auto count = audio->captured_playback_bytes().size();
    std::this_thread::sleep_for(80ms);
    EXPECT_EQ(replay->status().progress_ms, position);
    EXPECT_EQ(audio->captured_playback_bytes().size(), count);
    replay->set_speed(1.5f);
    replay->set_volume(.25f);
    EXPECT_FLOAT_EQ(replay->status().speed, 1.5f);
    EXPECT_FLOAT_EQ(replay->status().volume, .25f);
    EXPECT_THROW(replay->set_volume(-1), std::invalid_argument);
    EXPECT_THROW(replay->set_speed(1.6f), std::invalid_argument);
    replay->resume();
    ASSERT_TRUE(eventually([&] {
        return replay->status().progress_ms > position;
    }));
    for (int i = 0; i < 3; ++i) {
        replay->pause();
        replay->resume();
    } // 恢复操作可能先于播放工作线程唤醒。
    CallState active;
    active.status = CallState::Active;
    active.state = "active";
    auto started = std::chrono::steady_clock::now();
    bus.publish(CallStateEvent{active});
    EXPECT_LT(std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - started).count(),
              500);
    EXPECT_EQ(replay->status().state, "idle");
    EXPECT_EQ(replay->status().preempted_count, 1);
    count = audio->captured_playback_bytes().size();
    std::this_thread::sleep_for(80ms);
    EXPECT_EQ(audio->captured_playback_bytes().size(), count);
    bus.publish(CallStateEvent{active});
    EXPECT_EQ(replay->status().preempted_count, 1);
    result(replay->play_message_audio("real-1s", "user_audio"));
    ASSERT_TRUE(eventually([&] {
        return replay->status().state == "idle";
    }));
    EXPECT_EQ(replay->status().progress_ms, replay->status().duration_ms);
    auto output = audio->captured_playback_bytes();
    ASSERT_GT(output.size(), 50000);
    EXPECT_LT(output.size(), 76000);
    int maximum = 0;
    for (std::size_t i = 0; i < output.size(); i += 2)
        maximum =
            std::max(maximum, std::abs(static_cast<int>(static_cast<std::int16_t>(audio_format::le(output, i, 2)))));
    EXPECT_GT(maximum, 100);
    EXPECT_LT(maximum, 6000);
}

TEST_F(LocalUxDiagnostics, WavReplayVolumeSilenceLiveChatAndAgentPreemption) {
    auto pcm = sine();
    auto wav = audio_format::wav(pcm, 16000, 1);
    result(sync->store_media("tts", "assistant_tts", wav, ".wav"));
    result(replay->play_message_audio("tts", "assistant_tts"));
    ASSERT_TRUE(eventually([&] {
        return replay->status().state == "idle";
    }));
    EXPECT_EQ(audio->captured_playback_bytes(), pcm);
    audio->flush_playback();
    replay->set_volume(0);
    result(replay->play_message_audio("tts", "assistant_tts"));
    ASSERT_TRUE(eventually([&] {
        return replay->status().state == "idle";
    }));
    auto silence = audio->captured_playback_bytes();
    EXPECT_EQ(silence.size(), pcm.size());
    EXPECT_TRUE(std::all_of(silence.begin(), silence.end(), [](auto b) {
        return b == std::byte{};
    }));
    replay->set_volume(1);
    start_chat();
    ASSERT_TRUE(chat);
    result(replay->play_message_audio("tts", "assistant_tts"));
    std::atomic<int> live{};
    std::atomic<bool> live_done{};
    auto completion = bus.subscribe<AudioPlaybackStateEvent>([&](const auto& e) {
        if (e.outcome == AudioPlaybackOutcome::Completed && !e.stream_id.starts_with("replay:"))
            live_done = true;
    });
    auto sub = bus.subscribe<LiveAudioPreemptEvent>([&](const auto& e) {
        if (e.source.starts_with("chat_ws:")) {
            ++live;
            EXPECT_EQ(replay->status().state, "idle");
        }
    });
    result(chat->send_text("preempt history"));
    ASSERT_TRUE(eventually([&] {
        return live > 0;
    }));
    EXPECT_EQ(replay->status().state, "idle");
    EXPECT_EQ(replay->status().preempted_count, 1);
    ASSERT_TRUE(eventually([&] {
        return live_done.load();
    }));
    result(replay->play_message_audio("tts", "assistant_tts"));
    bus.publish(AgentStateEvent{"speaking"});
    EXPECT_EQ(replay->status().state, "idle");
    EXPECT_EQ(replay->status().preempted_count, 2);
    EXPECT_THROW(result(replay->play_message_audio("missing", "assistant_tts")), std::runtime_error);
    EXPECT_EQ(replay->status().state, "idle");
    result(sync->store_media("broken", "user_audio", {std::byte{1}, std::byte{2}}, ".m4a"));
    EXPECT_THROW(result(replay->play_message_audio("broken", "user_audio")), std::runtime_error);
    EXPECT_EQ(replay->status().state, "idle");
    result(replay->play_message_audio("tts", "assistant_tts"));
    replay->pause();
    bus.publish(AudioPlaybackStateEvent{replay->status().stream_id, AudioPlaybackOutcome::Failed, "simulated device failure"});
    ASSERT_TRUE(eventually([&] {
        return replay->status().state == "idle";
    }));
    EXPECT_EQ(replay->status().preempted_count, 2);
    replay->set_speed(.8f);
    EXPECT_FLOAT_EQ(replay->status().speed, .8f);
    EXPECT_THROW(replay->set_volume(1.01f), std::invalid_argument);
    result(replay->play_message_audio("tts", "assistant_tts"));
    replay->stop();
    EXPECT_EQ(replay->status().state, "idle");
    replay->pause();
    replay->resume();
    EXPECT_EQ(replay->status().state, "idle");
}

TEST_F(LocalUxDiagnostics, DraftAnchorPromptsPersistAcrossReloadAndValidateUtf8) {
    result(ux->save_draft("server/A", "草稿 A", "/staged/a.png"));
    result(ux->save_draft("server/B", "draft B", ""));
    result(ux->set_reading_anchor("server/A", "message-A"));
    std::string sixty;
    for (int i = 0; i < 60; ++i)
        sixty += "天";
    std::vector<std::string> prompts(12, sixty);
    result(ux->set_quick_prompts(prompts));
    EXPECT_THROW(result(ux->set_quick_prompts(std::vector<std::string>(13, "a"))), std::length_error);
    auto too_long = prompts;
    too_long[0] += "依";
    EXPECT_THROW(result(ux->set_quick_prompts(too_long)), std::length_error);
    EXPECT_THROW(result(ux->set_quick_prompts({std::string("\xc0\xaf", 2)})), std::invalid_argument);
    EXPECT_EQ(result(ux->list_quick_prompts()), prompts);
    auto before = storage::read(root / "ux/local_ux.json");
    EXPECT_THROW(result(ux->save_draft("", "invalid", "")), std::invalid_argument);
    EXPECT_EQ(storage::read(root / "ux/local_ux.json"), before);
    struct stat st{};
    ASSERT_EQ(::stat((root / "ux/local_ux.json").c_str(), &st), 0);
    EXPECT_EQ(st.st_mode & 0777, 0600);
    ASSERT_TRUE(manager.unload_module("local_ux"));
    EXPECT_THROW(ux->list_quick_prompts(), std::runtime_error);
    ux.reset();
    expect_unmapped("local_ux");
    ASSERT_TRUE(manager.load_module({"local_ux", {}, agentluo::encode_module_config(ux_config())}));
    ux = services.find<ILocalUxService>();
    auto a = result(ux->load_draft("server/A")), b = result(ux->load_draft("server/B"));
    ASSERT_TRUE(a);
    ASSERT_TRUE(b);
    EXPECT_EQ(a->text, "草稿 A");
    EXPECT_EQ(a->staged_image_path, "/staged/a.png");
    EXPECT_EQ(b->text, "draft B");
    EXPECT_EQ(result(ux->get_reading_anchor("server/A")), "message-A");
    EXPECT_TRUE(result(ux->get_reading_anchor("server/B")).empty());
    EXPECT_EQ(result(ux->list_quick_prompts()), prompts);
    result(ux->clear_draft("server/A"));
    EXPECT_FALSE(result(ux->load_draft("server/A")));
    EXPECT_TRUE(result(ux->load_draft("server/B")));
}

TEST_F(LocalUxDiagnostics, CacheScopesQuotaAndProtectedTtsSurviveSoftDependencyReload) {
    std::vector<std::byte> image(1024, std::byte{42});
    auto ip = result(sync->store_media("img", "image", image, ".png"));
    store_m4a();
    auto wav = audio_format::wav(sine(), 16000, 1);
    auto tts = result(sync->store_media("tts", "assistant_tts", wav, ".wav"));
    auto original = storage::read(tts);
    auto stats = result(ux->cache_stats());
    EXPECT_EQ(stats.image.files, 1);
    EXPECT_EQ(stats.image.bytes, 1024);
    EXPECT_EQ(stats.user_audio.files, 1);
    EXPECT_EQ(stats.assistant_tts.files, 1);
    EXPECT_EQ(stats.assistant_tts.bytes, wav.size());
    EXPECT_THROW(result(ux->prune_cache("assistant_tts")), std::invalid_argument);
    result(ux->prune_cache("image"));
    EXPECT_FALSE(std::filesystem::exists(ip));
    EXPECT_TRUE(result(sync->get_media_path("img", "image")).empty());
    EXPECT_EQ(result(ux->cache_stats()).user_audio.files, 1);
    EXPECT_EQ(storage::read(tts), original);
    result(ux->prune_cache("user_audio"));
    EXPECT_TRUE(result(sync->get_media_path("real-1s", "user_audio")).empty());
    EXPECT_EQ(storage::read(tts), original);
    store_m4a();
    result(sync->store_media("img2", "image", image, ".png"));
    result(ux->set_cache_quota_mib(0));
    stats = result(ux->cache_stats());
    EXPECT_EQ(stats.image.files, 0);
    EXPECT_EQ(stats.user_audio.files, 0);
    EXPECT_EQ(stats.assistant_tts.files, 1);
    EXPECT_EQ(storage::read(tts), original);
    result(ux->prune_cache("all"));
    EXPECT_EQ(storage::read(tts), original);
    replay.reset();
    ASSERT_TRUE(manager.unload_module("audio_replay"));
    sync.reset();
    ASSERT_TRUE(manager.unload_module("sync_sqlite"));
    EXPECT_EQ(result(ux->cache_stats()).assistant_tts.files, 0);
    result(ux->prune_cache("all"));
    ux.reset();
    ASSERT_TRUE(manager.unload_module("local_ux"));
    ASSERT_TRUE(manager.load_module({"local_ux", {}, agentluo::encode_module_config(ux_config())}));
    ux = services.find<ILocalUxService>();
    ASSERT_TRUE(manager.load_module({"sync_sqlite", {}, agentluo::encode_module_config({{"data_dir", (root / "cache").string()}})}));
    sync = services.find<ISyncService>();
    stats = result(ux->cache_stats());
    EXPECT_EQ(stats.quota_mib, 0);
    EXPECT_EQ(stats.assistant_tts.files, 1);
    EXPECT_EQ(storage::read(tts), original);
}

TEST_F(LocalUxDiagnostics, ConnectivityRedactionAndHeadlessCommands) {
    auto ok = result(diag->probe_connectivity(url, 1000));
    EXPECT_EQ(ok.category, "OK");
    EXPECT_EQ(ok.http_status, 200);
    EXPECT_GE(ok.latency_ms, 0);
    auto not_found = result(diag->probe_connectivity(url + "/missing", 1000));
    EXPECT_EQ(not_found.category, "HTTP");
    EXPECT_EQ(not_found.http_status, 404);
    // 预留未使用的本地 TCP 端口但不监听。无需外部 DNS/网络。
    int fd = ::socket(AF_INET, SOCK_STREAM, 0);
    ASSERT_GE(fd, 0);
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    ASSERT_EQ(::bind(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)), 0);
    socklen_t length = sizeof(addr);
    ASSERT_EQ(::getsockname(fd, reinterpret_cast<sockaddr*>(&addr), &length), 0);
    auto bad = result(diag->probe_connectivity("http://127.0.0.1:" + std::to_string(ntohs(addr.sin_port)), 200));
    ::close(fd);
    EXPECT_TRUE(bad.category == "TCP" || bad.category == "TIMEOUT");
    EXPECT_EQ(bad.http_status, 0);
    const std::string secret =
        "Bearer bearer-secret {\"token\":\"token-secret\", \"password\" : \"pass-secret\", \"api_key\":\"api-secret\"}";
    const auto clean = diag->redact_sensitive(secret);
    for (auto s : {"bearer-secret", "token-secret", "pass-secret", "api-secret"})
        EXPECT_EQ(clean.find(s), std::string::npos);
    EXPECT_NE(clean.find("[REDACTED]"), std::string::npos);
    auto escaped = diag->redact_sensitive(R"({"password":"secret\"suffix","api_key":"second\\suffix"})");
    EXPECT_EQ(escaped.find("suffix"), std::string::npos);
    EXPECT_EQ(diag->redact_sensitive(R"({"password":"Bearer secret\"suffix"})").find("suffix"), std::string::npos);
    diag->record_log("info", "cli", secret);
    bus.publish(SystemAlertEvent{"warning", "test", "Bearer event-secret"});
    auto output = (root / "logs.ndjson").string();
    result(diag->export_redacted_logs(output));
    auto exported = storage::read(output);
    for (auto s : {"bearer-secret", "token-secret", "pass-secret", "api-secret", "event-secret"})
        EXPECT_EQ(exported.find(s), std::string::npos);
    struct stat st{};
    ASSERT_EQ(::stat(output.c_str(), &st), 0);
    EXPECT_EQ(st.st_mode & 0777, 0600);
    EXPECT_TRUE(command("/help").ok);
    auto probe = command("/probe " + url);
    EXPECT_TRUE(probe.ok);
    EXPECT_EQ(probe.data.at("category"), "OK");
    EXPECT_TRUE(command("/probe").ok);
    const auto modules = command("/modules");
    ASSERT_TRUE(modules.ok) << modules.output;
    EXPECT_EQ(Json::parse(modules.output), modules.data);
    for (const auto& module : modules.data) {
        EXPECT_EQ(module.size(), 5u);
        for (const auto* field : {"id", "state", "path", "requires", "optional"})
            EXPECT_TRUE(module.contains(field));
    }
    for (const auto* field : {"token", "password", "config"})
        EXPECT_EQ(modules.output.find(field), std::string::npos);
    auto missing = command("/say no module");
    EXPECT_FALSE(missing.ok);
    EXPECT_NE(missing.output.find("chat_ws"), std::string::npos);
    EXPECT_FALSE(command("/dynamics").ok);
    EXPECT_FALSE(command("/post test").ok);
    EXPECT_FALSE(command("/call").ok);
    EXPECT_FALSE(command("/hangup").ok);
    start_chat();
    ASSERT_TRUE(chat);
    auto said = command("/say 你好，天依");
    EXPECT_TRUE(said.ok) << said.output;
    EXPECT_TRUE(said.data.at("ok"));
    auto script = pump(diag->run_script({"/help", "/probe " + url, "/modules", "/say script text", "/unknown"}));
    ASSERT_EQ(script.size(), 5);
    for (std::size_t i = 0; i < 4; ++i)
        EXPECT_TRUE(script[i].ok) << script[i].output;
    EXPECT_FALSE(script[4].ok);
    for (const auto* id : {"diagnostics", "kernel", "host"}) {
        const auto rejected = command(std::string("/unload ") + id);
        EXPECT_FALSE(rejected.ok);
        EXPECT_EQ(rejected.output, "operation is not permitted");
    }
    EXPECT_FALSE(command("/unload auth").ok);
    for (const auto* id : {"../invalid", "", "bad token=request-secret", "password=request-secret"}) {
        const auto rejected = command(std::string("/load ") + id);
        EXPECT_FALSE(rejected.ok);
        EXPECT_EQ(rejected.output, "invalid module request");
        EXPECT_EQ(rejected.output.find("request-secret"), std::string::npos);
        EXPECT_TRUE(rejected.data.empty());
    }
    EXPECT_TRUE(command("/unload local_ux").ok);
    ux.reset();
    expect_unmapped("local_ux");
    EXPECT_TRUE(command("/load local_ux").ok);
    ux = services.find<ILocalUxService>();
    ASSERT_TRUE(ux);
}

TEST_F(LocalUxDiagnostics, TokenFieldTableNestedJsonAndEveryExportedLogFieldAreRedacted) {
    for (const auto* key : {"token",
                            "login_token",
                            "message_token",
                            "sync_token",
                            "password",
                            "new_password",
                            "api_key",
                            "x-avatar-token"}) {
        const auto secret = std::string(key) + "-private-value\"tail\\end";
        const auto object = Json{{"nested", Json::array({Json{{key, secret}}})}};
        for (const auto& text : {object.dump(), Json{{"body", object.dump()}}.dump()}) {
            const auto clean = diag->redact_sensitive(text);
            EXPECT_EQ(clean.find("private-value"), std::string::npos);
            EXPECT_EQ(clean.find("tail"), std::string::npos);
            diag->record_log(text, text, text);
        }
    }
    const auto long_message = Json{{"login_token", "private-value" + std::string(20000, 'x')}}.dump();
    diag->record_log("info", "test", long_message);
    bus.publish(SystemAlertEvent{"warning", "test", Json{{"sync_token", "event-private-value"}}.dump()});
    auto path = (root / "token-logs.ndjson").string();
    result(diag->export_redacted_logs(path));
    const auto exported = storage::read(path);
    EXPECT_EQ(exported.find("private-value"), std::string::npos);
    EXPECT_EQ(exported.find("tail"), std::string::npos);
    EXPECT_NE(exported.find("[REDACTED]"), std::string::npos);
    std::istringstream lines(exported);
    std::string line;
    while (std::getline(lines, line))
        EXPECT_TRUE(Json::parse(line).is_object());
}

TEST_F(LocalUxDiagnostics, DiagnosticsReloadRetainsInjectedProfileForModuleCommands) {
    result(ux->save_draft("reload-profile", "preserved"));
    diag.reset();
    ASSERT_TRUE(manager.reload_module("diagnostics")) << manager.last_error();
    diag = services.find<IDiagnosticsService>();
    ASSERT_TRUE(diag);
    ASSERT_TRUE(command("/unload local_ux").ok);
    ux.reset();
    ASSERT_TRUE(command("/load local_ux").ok);
    ux = services.find<ILocalUxService>();
    ASSERT_TRUE(ux);
    const auto draft = result(ux->load_draft("reload-profile"));
    ASSERT_TRUE(draft);
    EXPECT_EQ(draft->text, "preserved");
    // 跨卸载的重建必须由调用方重新传入注入配置；管理器目前没有有效配置快照 API。
    diag.reset();
    ASSERT_TRUE(manager.unload_module("diagnostics"));
    expect_unmapped("diagnostics");
    ASSERT_TRUE(manager.load_module({"diagnostics", {}, agentluo::encode_module_config({{"profile_path", (root / "profile.json").string()}})}));
    diag = services.find<IDiagnosticsService>();
    ASSERT_TRUE(diag);
    EXPECT_TRUE(command("/unload local_ux").ok);
    ux.reset();
    EXPECT_TRUE(command("/load local_ux").ok);
    ux = services.find<ILocalUxService>();
    ASSERT_TRUE(ux);
    EXPECT_TRUE(result(ux->load_draft("reload-profile")));
}

TEST_F(LocalUxDiagnostics, DisabledCandidateConfigurationIsResolvedOnlyByHost) {
    ASSERT_TRUE(command("/unload local_ux").ok);
    ux.reset();
    const Json candidate_config{{"data_dir", (root / "disabled-ux").string()},
                                {"token", "candidate-token-secret"}, {"password", "candidate-password-secret"}};
    ASSERT_TRUE(manager.load_modules(agentluo::parse_module_specs(Json{{"modules", Json::array({
        {{"id", "local_ux"}, {"enabled", false}, {"config", candidate_config}}
    })}}))) << manager.last_error();
    EXPECT_FALSE(services.find<ILocalUxService>());
    const auto loaded = command("/load local_ux");
    ASSERT_TRUE(loaded.ok) << loaded.output;
    EXPECT_EQ(loaded.data, (Json{{"id", "local_ux"}}));
    EXPECT_EQ(Json::parse(manager.module_configuration("local_ux")->config.payload), candidate_config);
    ux = services.find<ILocalUxService>();
    ASSERT_TRUE(ux);
    result(ux->save_draft("candidate", "host config"));
    EXPECT_TRUE(command("/unload local_ux").ok);
    ux.reset();
    EXPECT_TRUE(command("/load local_ux").ok);
    ux = services.find<ILocalUxService>();
    ASSERT_TRUE(ux);
    const auto draft = result(ux->load_draft("candidate"));
    ASSERT_TRUE(draft);
    EXPECT_EQ(draft->text, "host config");
    const auto listed = command("/modules");
    EXPECT_EQ(listed.output.find("candidate-token-secret"), std::string::npos);
    EXPECT_EQ(listed.output.find("candidate-password-secret"), std::string::npos);
}

TEST_F(LocalUxDiagnostics, ProductionControlDeniesUnknownSubjectsAndPropagatesFullQueueAndShutdown) {
    {
        ResourceScope unknown({"untrusted", {}});
        EXPECT_EQ(result(control_host.service->list()).code, KernelControlCode::Denied);
    }
    std::vector<std::future<KernelControlResult>> queued;
    {
        ResourceScope identity({"diagnostics", {}});
        for (std::size_t index = 0; index < runtime::KernelControlPolicy::kMaxPending; ++index)
            queued.push_back(control_host.service->list());
    }
    // No owner tick: the diagnostics worker must propagate the provider's rejection.
    auto full = result(diag->execute_command("/load local_ux"));
    EXPECT_FALSE(full.ok);
    EXPECT_EQ(full.output, "owner queue is full");
    manager.tick_all(.001);
    for (auto& future : queued)
        EXPECT_TRUE(result(std::move(future)).ok());
    const auto audit = control_host.provider.audit();
    EXPECT_TRUE(std::any_of(audit.begin(), audit.end(), [](const auto& entry) {
        return entry.subject == "diagnostics" && entry.action == KernelControlAction::Load &&
               entry.code == KernelControlCode::QueueFull;
    }));
    control_host.provider.shutdown();
    {
        ResourceScope host_identity({"host", {}});
        services.register_service<IKernelControlService>(control_host.service);
    }
    const auto stopped = result(diag->execute_command("/modules"));
    EXPECT_FALSE(stopped.ok);
    EXPECT_EQ(stopped.output, "host control stopped");
    {
        ResourceScope host_identity({"host", {}});
        EXPECT_TRUE(services.unregister_service<IKernelControlService>());
    }
    EXPECT_TRUE(command("/help").ok);
}

TEST_F(LocalUxDiagnostics, RealHostDeadlineExpiresWithoutOwnerTick) {
    const auto expired = result(diag->execute_command("/modules"));
    EXPECT_FALSE(expired.ok);
    EXPECT_EQ(expired.output, "request deadline expired");
    const auto audit = control_host.provider.audit();
    ASSERT_FALSE(audit.empty());
    EXPECT_EQ(audit.back().subject, "diagnostics");
    EXPECT_EQ(audit.back().code, KernelControlCode::Expired);
    // Drain the expired owner's queue lease only after the worker has completed.
    manager.tick_all(.001);
}

TEST_F(LocalUxDiagnostics, HostFailureDoesNotExposeEffectiveConfigurationOrExceptionText) {
    const auto missing_path = (root / "config-secret-token-password.so").string();
    ASSERT_TRUE(manager.load_modules(agentluo::parse_module_specs(Json{{"modules", Json::array({
        {{"id", "broken_candidate"}, {"enabled", false}, {"path", missing_path},
         {"config", {{"token", "token-secret"}, {"password", "password-secret"}}}}
    })}})));
    const auto failed = command("/load broken_candidate");
    EXPECT_FALSE(failed.ok);
    EXPECT_EQ(failed.output, "module operation failed");
    EXPECT_TRUE(failed.data.empty());
    for (const auto* secret : {"token", "password", "config", "secret"})
        EXPECT_EQ(failed.output.find(secret), std::string::npos);
}

TEST_F(LocalUxDiagnostics, AllThreeHotUnloadPendingCommandsAndStandaloneSoftDegradation) {
    store_m4a();
    result(replay->play_message_audio("real-1s", "user_audio"));
    ASSERT_TRUE(eventually([&] {
        return replay->status().progress_ms > 0;
    }));
    ASSERT_TRUE(manager.unload_module("audio_replay"));
    EXPECT_EQ(replay->status().state, "idle");
    EXPECT_THROW(replay->play_message_audio("real-1s", "user_audio"), std::runtime_error);
    replay.reset();
    expect_unmapped("audio_replay");
    auto pending = diag->execute_command("/modules");
    EXPECT_EQ(pending.wait_for(100ms), std::future_status::timeout);
    // Do not tick between submission, unload, future completion and retained-handle checks.
    ASSERT_TRUE(manager.unload_module("diagnostics"));
    ASSERT_EQ(pending.wait_for(1s), std::future_status::ready);
    EXPECT_FALSE(pending.get().ok);
    EXPECT_THROW(diag->execute_command("/help"), std::runtime_error);
    EXPECT_THROW(diag->record_log("info", "test", "stopped"), std::runtime_error);
    const auto path = (std::filesystem::path(AGENTLUO_TEST_MODULE_DIR) / "libmod_diagnostics.so").string();
    auto mapped = ::dlopen(path.c_str(), RTLD_NOW | RTLD_NOLOAD);
    EXPECT_NE(mapped, nullptr);
    if (mapped)
        ::dlclose(mapped);
    diag.reset();
    ASSERT_TRUE(manager.unload_module("local_ux"));
    ux.reset();
    audio.reset();
    sync.reset();
    auth.reset();
    manager.unload_all();
    const auto audit = control_host.provider.audit();
    EXPECT_TRUE(std::any_of(audit.begin(), audit.end(), [](const auto& entry) {
        return entry.subject == "diagnostics" && entry.code == KernelControlCode::Cancelled;
    }));
    expect_unmapped("diagnostics");
    expect_unmapped("local_ux");
    control_host.provider.shutdown();
    manager.tick_all(.001);
    ASSERT_TRUE(manager.load_module({"diagnostics"}));
    diag = services.find<IDiagnosticsService>();
    ASSERT_TRUE(diag);
    EXPECT_TRUE(command("/help").ok);
    EXPECT_FALSE(command("/say missing").ok);
    for (const auto* line : {"/modules", "/load local_ux", "/unload local_ux"}) {
        const auto missing = command(line);
        EXPECT_FALSE(missing.ok);
        EXPECT_EQ(missing.output, "module unavailable: kernel control");
    }
    EXPECT_TRUE(command("/probe " + url).ok);
    ASSERT_TRUE(manager.load_module({"local_ux", {}, agentluo::encode_module_config(ux_config())}));
    ux = services.find<ILocalUxService>();
    ASSERT_TRUE(ux);
    result(ux->save_draft("offline", "no network"));
    EXPECT_EQ(result(ux->load_draft("offline"))->text, "no network");
    auto empty = result(ux->cache_stats());
    EXPECT_EQ(empty.image.files, 0);
    EXPECT_EQ(empty.user_audio.files, 0);
    EXPECT_EQ(empty.assistant_tts.files, 0);
    result(ux->prune_cache("all"));
    ux.reset();
    diag.reset();
    manager.unload_all();
    expect_unmapped("local_ux");
    expect_unmapped("diagnostics");
    EXPECT_FALSE(manager.load_module({"audio_replay"}));
    EXPECT_FALSE(services.find<IAudioReplayService>());
}
}
