/**
 * 依赖聊天、音频与同步模块测试夹具，验证消息确认、媒体流和音频队列行为。
 */
/**
 * 依赖聊天、音频与同步模块测试夹具，验证消息确认、媒体流和音频队列行为。
 */
#include "mod_chat_ws/ack_tracker.hpp"
#include "mod_chat_ws/memory.hpp"
#include "mod_chat_ws/wire.hpp"
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/audio.hpp>
#include <agentluo/contracts/audio_codec.hpp>
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/base.hpp>
#include <agentluo/contracts/chat.hpp>
#include <agentluo/contracts/json.hpp>
#include <agentluo/contracts/live2d.hpp>
#include <agentluo/contracts/sync.hpp>
#include <agentluo/contracts/system.hpp>
#include <agentluo/kernel/module_manager.hpp>
#include <agentluo/support/async_service.hpp>
#include <agentluo/support/audio_format.hpp>
#include <agentluo/support/http_client.hpp>
#include <agentluo/support/module_config.hpp>
#include <agentluo/support/storage_utils.hpp>
#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <csignal>
#include <cstddef>
#include <cstdlib>
#include <fcntl.h>
#include <filesystem>
#include <future>
#include <gtest/gtest.h>
#include <iostream>
#include <mutex>
#include <numbers>
#include <optional>
#include <set>
#include <span>
#include <sqlite3.h>
#include <stdexcept>
#include <string>
#include <sys/wait.h>
#include <thread>
#include <unistd.h>
#include <utility>
#include <vector>

namespace {
using namespace agentluo;
using namespace std::chrono_literals;
const char* chat_regression_mock = R"PY(
import runpy, sys, json
from aiohttp import web
scope = runpy.run_path(sys.argv[1], run_name="chat_regression_mock")
state = scope["STATE"]
attempts = {}
original_receive = web.WebSocketResponse.receive
async def receive(ws, *args, **kwargs):
    message = await original_receive(ws, *args, **kwargs)
    if ws in state.chat_clients and isinstance(message.data, str):
        frame = json.loads(message.data)
        if frame.get("type") == "user_text":
            key = frame["client_msg_id"]
            attempts[key] = attempts.get(key, 0) + 1
    return message
web.WebSocketResponse.receive = receive
async def regression(request):
    options = await request.json()
    if "attempts" in options:
        return web.json_response({"count": attempts.get(options["attempts"], 0)})
    for ws in list(state.chat_clients):
        if ws.closed:
            continue
        try:
            for frame in options.get("frames", []):
                await ws.send_json(frame)
            for _ in range(options.get("repeat", 0)):
                await ws.send_json(options["frame"])
        except ConnectionResetError:
            pass
    return web.json_response({"ok":True})
original_create = scope["create_app"]
def create_app():
    app = original_create()
    app.router.add_post("/__regression/chat", regression)
    return app
scope["main"].__globals__["create_app"] = create_app
sys.argv = [sys.argv[1]] + sys.argv[2:]
scope["main"]()
)PY";

TEST(ChatMemory, MetadataNodesAndCapacityShareOneByteBudget) {
    chat::detail::memory::Budget memory(16 * 1024);
    {
        std::pmr::set<int> seen(&memory);
        int packets{};
        EXPECT_THROW(
            {
                for (; packets < 8192; ++packets)
                    seen.insert(packets);
            },
            std::bad_alloc);
        EXPECT_GT(packets, 0);
        EXPECT_LT(packets, 8192);
        EXPECT_LE(memory.peak(), memory.limit());
        const auto before = memory.used();
        EXPECT_THROW(chat::detail::memory::Reservation(memory, memory.limit()), std::length_error);
        EXPECT_EQ(memory.used(), before);
    }
    EXPECT_EQ(memory.used(), 0u);
}
TEST(ChatMemory, ConcurrentReservationsCannotExceedSharedLimit) {
    chat::detail::memory::Budget memory(8192);
    std::atomic<int> attempted{}, accepted{};
    std::promise<void> all_attempted, release;
    auto released = release.get_future().share();
    std::vector<std::thread> producers;
    for (int i = 0; i < 8; ++i)
        producers.emplace_back([&] {
            std::optional<chat::detail::memory::Reservation> reservation;
            try {
                reservation.emplace(memory, 2048);
                ++accepted;
            } catch (const std::length_error&) {
            }
            if (++attempted == 8)
                all_attempted.set_value();
            released.wait();
        });
    EXPECT_EQ(all_attempted.get_future().wait_for(2s), std::future_status::ready);
    EXPECT_EQ(accepted, 4);
    EXPECT_EQ(memory.used(), memory.limit());
    EXPECT_EQ(memory.peak(), memory.limit());
    release.set_value();
    for (auto& producer : producers)
        producer.join();
    EXPECT_EQ(memory.used(), 0u);
}
TEST(ChatMemory, WavOwnershipTransferKeepsCapacityChargedWithoutFinalPcmCopy) {
    chat::detail::memory::Budget memory(64 * 1024);
    {
        chat::detail::memory::WavBuffer stream(memory);
        const std::vector<std::byte> pcm(2048, std::byte{0x2a});
        stream.append(pcm);
        stream.append(pcm);
        const auto pointer = stream.pcm().data() - 44;
        const auto charged = memory.used();
        const auto peak = memory.peak();
        auto wav = stream.take_wav(24000, 1);
        EXPECT_EQ(wav.bytes.data(), pointer);
        EXPECT_EQ(memory.used(), charged);
        EXPECT_EQ(memory.peak(), peak);
        auto parsed = audio_format::parse(wav.bytes);
        EXPECT_EQ(parsed.pcm.size(), pcm.size() * 2);
        EXPECT_TRUE(std::all_of(parsed.pcm.begin(), parsed.pcm.end(), [](auto sample) {
            return sample == std::byte{0x2a};
        }));
        EXPECT_EQ(audio_format::le(wav.bytes, 4, 4), wav.bytes.size() - 8);
        EXPECT_EQ(audio_format::le(wav.bytes, 40, 4), wav.bytes.size() - 44);
    }
    EXPECT_EQ(memory.used(), 0u);
}
TEST(ChatMemory, TransferredWavOutlivesClearedAndReusedStreamWithoutLosingCharge) {
    chat::detail::memory::Budget memory(64 * 1024);
    std::optional<chat::detail::memory::OwnedWav> transferred;
    std::size_t transferred_bytes{};
    {
        chat::detail::memory::WavBuffer stream(memory);
        stream.append(std::vector<std::byte>(2048));
        transferred_bytes = memory.used();
        transferred.emplace(stream.take_wav(24000, 1));
        stream.clear();
        EXPECT_EQ(memory.used(), transferred_bytes);
        stream.append(std::vector<std::byte>(2048));
        EXPECT_GT(memory.used(), transferred_bytes);
    }
    EXPECT_EQ(memory.used(), transferred_bytes);
    transferred.reset();
    EXPECT_EQ(memory.used(), 0u);
}
TEST(ChatMemory, ReallocationPeakAndInFlightTaskRemainChargedOnFutureError) {
    chat::detail::memory::Budget memory(8192);
    {
        chat::detail::memory::WavBuffer stream(memory);
        stream.append(std::vector<std::byte>(3000));
        const auto before = memory.used();
        // 新旧缓冲同时存在，不能只按追加后的逻辑长度放行。
        EXPECT_THROW(stream.append(std::vector<std::byte>(3000)), std::length_error);
        EXPECT_EQ(stream.pcm().size(), 3000u);
        EXPECT_EQ(memory.used(), before);
    }
    ServiceExecutor worker;
    std::promise<void> entered, release;
    auto released = release.get_future().share();
    auto future = worker.submit([allocation = chat::detail::memory::Reservation(memory, 6000), &entered, released] {
        entered.set_value();
        released.wait();
        throw std::runtime_error("controlled storage failure");
    });
    const auto status = entered.get_future().wait_for(2s);
    EXPECT_EQ(status, std::future_status::ready);
    EXPECT_EQ(memory.used(), 6000u);
    EXPECT_THROW(chat::detail::memory::Reservation(memory, 3000), std::length_error);
    release.set_value();
    ASSERT_EQ(future.wait_for(2s), std::future_status::ready);
    EXPECT_THROW(future.get(), std::runtime_error);
    worker.stop();
    EXPECT_EQ(memory.used(), 0u);
    EXPECT_LE(memory.peak(), memory.limit());
}

struct ChatConsumerGate {
    std::mutex mutex;
    std::condition_variable changed;
    bool entered{}, released{};
    void enter() {
        std::unique_lock lock(mutex);
        entered = true;
        changed.notify_all();
        changed.wait(lock, [&] {
            return released;
        });
    }
    bool wait() {
        std::unique_lock lock(mutex);
        return changed.wait_for(lock, 3s, [&] {
            return entered;
        });
    }
    void release() {
        std::lock_guard lock(mutex);
        released = true;
        changed.notify_all();
    }
    struct ReleaseOnExit {
        std::shared_ptr<ChatConsumerGate> gate;
        ~ReleaseOnExit() {
            gate->release();
        }
    };
};
template <class Predicate> bool eventually(Predicate predicate, std::chrono::milliseconds timeout = 8000ms) {
    const auto deadline = std::chrono::steady_clock::now() + timeout;
    do {
        if (predicate())
            return true;
        std::this_thread::sleep_for(10ms);
    } while (std::chrono::steady_clock::now() < deadline);
    return predicate();
}
template <class T> T result(std::future<T> future) {
    if (future.wait_for(15s) != std::future_status::ready)
        throw std::runtime_error("future did not complete in 15 seconds");
    return future.get();
}
std::vector<std::byte> sine(int rate = 16000) {
    std::vector<std::byte> pcm(static_cast<std::size_t>(rate) * 2);
    for (int i = 0; i < rate; ++i)
        audio_format::put(pcm,
                          i * 2,
                          static_cast<std::uint16_t>(
                              static_cast<std::int16_t>(12000 * std::sin(2 * std::numbers::pi * 440 * i / rate))),
                          2);
    return pcm;
}
class ChatAudio : public ::testing::Test {
  protected:
    std::filesystem::path root;
    std::string url;
    pid_t child{-1};
    EventBus bus;
    ServiceRegistry services;
    ModuleManager manager{bus, services, AGENTLUO_TEST_MODULE_DIR, agentluo::validate_contracts_abi};
    std::shared_ptr<IAuthService> auth;
    std::shared_ptr<ISyncService> sync;
    std::shared_ptr<IAudioService> audio;
    std::shared_ptr<IChatService> chat;
    Json control(Json body) {
        return http::request("POST", url + "/__mock/control", body).checked();
    }
    void SetUp() override {
        auto pattern = (std::filesystem::temp_directory_path() / "agentluo-chataudio-XXXXXX").string();
        char* made = ::mkdtemp(pattern.data());
        ASSERT_NE(made, nullptr);
        root = made;
        const auto ready = (root / "ready").string();
        child = ::fork();
        ASSERT_GE(child, 0);
        if (child == 0) {
            int log = ::open((root / "mock.log").c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0600);
            if (log >= 0) {
                ::dup2(log, STDOUT_FILENO);
                ::dup2(log, STDERR_FILENO);
                ::close(log);
            }
            ::execl(AGENTLUO_TEST_PYTHON,
                    AGENTLUO_TEST_PYTHON,
                    "-c",
                    chat_regression_mock,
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
        ASSERT_TRUE(eventually(
            [&] {
                int status{};
                if (::waitpid(child, &status, WNOHANG) == child) {
                    child = -1;
                    return true;
                }
                return std::filesystem::exists(ready);
            },
            8000ms));
        ASSERT_GT(child, 0) << storage::read(root / "mock.log");
        ASSERT_TRUE(std::filesystem::exists(ready));
        url = "http://127.0.0.1:" + storage::read(ready);
        ASSERT_TRUE(manager.load_module(
            {"auth",
             {},
             agentluo::encode_module_config(
                 {{"server_url", url}, {"data_dir", (root / "auth").string()}, {"timeout_ms", 2000}})}))
            << manager.last_error();
        auth = services.find<IAuthService>();
        ASSERT_TRUE(auth);
        result(auth->login(auth->server_url(), "dev", "password"));
        ASSERT_TRUE(manager.load_module(
            {"sync_sqlite",
             {},
             agentluo::encode_module_config({{"data_dir", (root / "cache").string()}, {"timeout_ms", 2000}})}))
            << manager.last_error();
        sync = services.find<ISyncService>();
        ASSERT_TRUE(sync);
        result(sync->synchronize());
        ASSERT_TRUE(manager.load_module({"codec_ffmpeg"})) << manager.last_error();
        ASSERT_TRUE(manager.load_module({"audio", {}, agentluo::encode_module_config({{"backend", "virtual"}})}))
            << manager.last_error();
        audio = services.find<IAudioService>();
        ASSERT_TRUE(audio);
        ASSERT_TRUE(manager.load_module({"chat_ws", {}, agentluo::encode_module_config({{"ack_timeout_ms", 300}})}))
            << manager.last_error();
        chat = services.find<IChatService>();
        ASSERT_TRUE(chat);
        ASSERT_TRUE(eventually([&] {
            return chat->chat_ready();
        }));
    }
    void TearDown() override {
        chat.reset();
        audio.reset();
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
        if (HasFailure() && std::filesystem::exists(root / "mock.log"))
            std::cerr << storage::read(root / "mock.log");
        if (!root.empty() && root.parent_path() == std::filesystem::temp_directory_path() &&
            root.filename().string().starts_with("agentluo-chataudio-"))
            std::filesystem::remove_all(root);
    }
    bool in_sqlite(const std::string& uuid) {
        std::filesystem::path path;
        for (const auto& entry : std::filesystem::recursive_directory_iterator(root / "cache"))
            if (entry.path().filename() == "cache.db")
                path = entry.path();
        if (path.empty())
            return false;
        sqlite3* raw{};
        if (sqlite3_open_v2(path.c_str(), &raw, SQLITE_OPEN_READONLY, nullptr) != SQLITE_OK) {
            if (raw)
                sqlite3_close(raw);
            return false;
        }
        std::unique_ptr<sqlite3, decltype(&sqlite3_close)> db(raw, sqlite3_close);
        sqlite3_busy_timeout(raw, 2000);
        sqlite3_stmt* statement{};
        if (sqlite3_prepare_v2(raw, "SELECT 1 FROM messages WHERE uuid=?", -1, &statement, nullptr) != SQLITE_OK)
            return false;
        std::unique_ptr<sqlite3_stmt, decltype(&sqlite3_finalize)> held(statement, sqlite3_finalize);
        sqlite3_bind_text(statement, 1, uuid.c_str(), -1, SQLITE_TRANSIENT);
        return sqlite3_step(statement) == SQLITE_ROW;
    }
};
TEST_F(ChatAudio, LowMemoryConfigurationRejectsOversizeWorkingSetAndRecovers) {
    chat.reset();
    ASSERT_TRUE(manager.reload_module(
        "chat_ws", agentluo::encode_module_config({{"working_memory_bytes", 64 * 1024}, {"ack_timeout_ms", 300}})))
        << manager.last_error();
    chat = services.find<IChatService>();
    ASSERT_TRUE(chat);
    ASSERT_TRUE(eventually([&] {
        return chat->chat_ready();
    }));
    std::atomic<int> rejected{}, delivered{}, fresh{};
    auto alerts = bus.subscribe<SystemAlertEvent>([&](const auto& event) {
        if (event.code == "CHAT_PROTOCOL" && event.message.find("budget") != std::string::npos)
            ++rejected;
    });
    auto messages = bus.subscribe<ChatMessageReceivedEvent>([&](const auto& event) {
        if (event.message.uuid == "working-set-overflow")
            ++delivered;
    });
    auto states = bus.subscribe<AgentStateEvent>([&](const auto& event) {
        if (event.state == "small-after-overflow")
            ++fresh;
    });
    http::request("POST",
                  url + "/__regression/chat",
                  {{"frames",
                    Json::array({{{"type", "agent_message"},
                                  {"payload",
                                   {{"uuid", "working-set-overflow"},
                                    {"packet_sequence", 0},
                                    {"is_final_package", true},
                                    {"text", std::string(32 * 1024, 'x')}}}}})}})
        .checked();
    ASSERT_TRUE(eventually([&] {
        return rejected > 0;
    }));
    ASSERT_TRUE(eventually([&] {
        return chat->chat_ready();
    }));
    http::request(
        "POST",
        url + "/__regression/chat",
        {{"frames",
          Json::array({{{"type", "agent_state_changed"}, {"payload", {{"state", "small-after-overflow"}}}}})}})
        .checked();
    ASSERT_TRUE(eventually([&] {
        return fresh == 1;
    }));
    EXPECT_EQ(delivered, 0);
}
TEST_F(ChatAudio, SaturatedInboundCleanupRejectsLateGenerationAndReconnects) {
    auto gate = std::make_shared<ChatConsumerGate>();
    std::atomic<int> stale{}, fresh{}, cleanup_rejections{};
    auto subscription = bus.subscribe<AgentStateEvent>([&](const auto& event) {
        if (event.state == "gate")
            gate->enter();
        else if (event.state == "stale")
            ++stale;
        else if (event.state == "fresh")
            ++fresh;
    });
    auto alerts = bus.subscribe<SystemAlertEvent>([&](const auto& event) {
        if (event.code == "CHAT_CLEANUP")
            ++cleanup_rejections;
    });
    ChatConsumerGate::ReleaseOnExit release{gate};
    http::request("POST",
                  url + "/__regression/chat",
                  {{"frames", Json::array({{{"type", "agent_state_changed"}, {"payload", {{"state", "gate"}}}}})}})
        .checked();
    ASSERT_TRUE(gate->wait());
    http::request("POST",
                  url + "/__regression/chat",
                  {{"repeat", 17}, {"frame", {{"type", "agent_state_changed"}, {"payload", {{"state", "stale"}}}}}})
        .checked();
    // 监督线程必须实际撞到满队列；旧代码在此处从线程抛出并 terminate。
    ASSERT_TRUE(eventually([&] {
        return cleanup_rejections > 0;
    }));
    chat->disconnect();
    chat->connect();
    gate->release();
    ASSERT_TRUE(eventually([&] {
        return chat->chat_ready();
    }));
    http::request("POST",
                  url + "/__regression/chat",
                  {{"frames", Json::array({{{"type", "agent_state_changed"}, {"payload", {{"state", "fresh"}}}}})}})
        .checked();
    ASSERT_TRUE(eventually([&] {
        return fresh == 1;
    }));
    EXPECT_EQ(stale, 0);
    EXPECT_TRUE(result(chat->send_text("after saturated reconnect")).at("ok"));
}
TEST_F(ChatAudio, StopWithSaturatedInboundDrainsSafelyAndMessageFuturesFail) {
    // 先阻塞出站 ACK，使 stop 同时面对正在执行和已排队的两个 future。
    std::atomic<int> nacks{};
    auto acknowledgements = bus.subscribe<ServerAckEvent>([&](const auto& event) {
        if (!event.receipt.value("ok", true))
            ++nacks;
    });
    control({{"chat_nacks", 1000}, {"chat_nack_retryable", true}});
    auto first = chat->send_text("stopped in flight");
    auto second = chat->send_text("stopped while queued");
    ASSERT_TRUE(eventually([&] {
        return nacks > 0;
    }));
    auto gate = std::make_shared<ChatConsumerGate>();
    auto subscription = bus.subscribe<AgentStateEvent>([gate](const auto& event) {
        if (event.state == "gate")
            gate->enter();
    });
    ChatConsumerGate::ReleaseOnExit release{gate};
    http::request("POST",
                  url + "/__regression/chat",
                  {{"frames", Json::array({{{"type", "agent_state_changed"}, {"payload", {{"state", "gate"}}}}})}})
        .checked();
    ASSERT_TRUE(gate->wait());
    http::request("POST",
                  url + "/__regression/chat",
                  {{"repeat", 16}, {"frame", {{"type", "agent_state_changed"}, {"payload", {{"state", "queued"}}}}}})
        .checked();
    EXPECT_EQ(first.wait_for(0ms), std::future_status::timeout);
    EXPECT_EQ(second.wait_for(0ms), std::future_status::timeout);
    auto retained = chat;
    chat.reset();
    auto releaser = std::async(std::launch::async, [retained, gate] {
        const bool stopping = eventually([&] {
            return !retained->chat_ready();
        });
        gate->release();
        return stopping;
    });
    EXPECT_TRUE(manager.unload_module("chat_ws")) << manager.last_error();
    EXPECT_TRUE(releaser.get());
    for (auto* future : {&first, &second}) {
        ASSERT_EQ(future->wait_for(2s), std::future_status::ready);
        EXPECT_THROW(future->get(), std::runtime_error);
    }
    EXPECT_THROW(retained->connect(), std::runtime_error);
}
TEST_F(ChatAudio, TextVoiceImageTouchAndAudioHotPlug) {
    std::atomic<int> expressions{}, nonzero{}, resets{}, touch_acks{};
    std::mutex received_mutex;
    std::string assistant;
    std::set<std::string> committed;
    auto e = bus.subscribe<ExpressionEvent>([&](const auto& value) {
        if (value.expression == "微笑脸")
            ++expressions;
    });
    auto l = bus.subscribe<LipSyncFrameEvent>([&](const auto& value) {
        EXPECT_GE(value.rms, 0);
        EXPECT_LE(value.rms, 1);
        EXPECT_FLOAT_EQ(value.rms, value.mouth_open);
        if (value.rms > 0)
            ++nonzero;
        else if (nonzero > 0)
            ++resets;
    });
    auto a = bus.subscribe<ServerAckEvent>([&](const auto& value) {
        if (value.receipt.value("received_event_type", "") == "user_touch" && value.receipt.value("ok", false))
            ++touch_acks;
    });
    auto m = bus.subscribe<ChatMessageReceivedEvent>([&](const auto& value) {
        std::lock_guard lock(received_mutex);
        if (value.message.role == "assistant")
            assistant = value.message.uuid;
        if (value.message.chat_index > 0)
            committed.insert(value.message.uuid);
    });
    control({{"chat_stream_audio", true}});
    const auto ack = result(chat->send_text("你好，洛天依"));
    ASSERT_TRUE(ack.at("ok"));
    const std::string user_uuid = ack.at("message_uuid");
    ASSERT_TRUE(eventually([&] {
        return in_sqlite(user_uuid);
    }));
    ASSERT_TRUE(eventually([&] {
        std::lock_guard lock(received_mutex);
        return committed.contains(user_uuid) && !assistant.empty();
    }));
    ASSERT_TRUE(eventually([&] {
        return expressions == 1 && nonzero > 0 && resets > 0;
    }));
    std::string tts_uuid;
    {
        std::lock_guard lock(received_mutex);
        tts_uuid = assistant;
    }
    std::string path;
    ASSERT_TRUE(eventually([&] {
        path = result(sync->get_media_path(tts_uuid, "assistant_tts"));
        return !path.empty();
    }));
    ASSERT_TRUE(std::filesystem::exists(path));
    const auto raw = storage::read(path);
    auto wav = audio_format::parse(std::as_bytes(std::span(raw.data(), raw.size())));
    EXPECT_EQ(wav.sample_rate, 24000);
    EXPECT_EQ(wav.channels, 1);
    EXPECT_FALSE(wav.pcm.empty());
    EXPECT_EQ(audio_format::le(std::as_bytes(std::span(raw.data(), raw.size())), 4, 4), raw.size() - 8);
    EXPECT_EQ(audio->captured_playback_bytes(), wav.pcm);
    const auto pcm = sine();
    const auto encoded = services.find<IAudioCodecService>()->encode_pcm_to_m4a(pcm, 16000, 1);
    EXPECT_EQ(encoded.duration_ms, 1000);
    EXPECT_EQ(encoded.mime_type, "audio/mp4");
    std::string m4a(reinterpret_cast<const char*>(encoded.bytes.data()), encoded.bytes.size());
    EXPECT_NE(m4a.find("ftyp"), std::string::npos);
    EXPECT_NE(m4a.find("moov"), std::string::npos);
    const auto voice = result(chat->send_voice_pcm(pcm, 16000));
    ASSERT_TRUE(voice.at("ok"));
    const std::string voice_uuid = voice.at("message_uuid");
    ASSERT_TRUE(eventually([&] {
        std::lock_guard lock(received_mutex);
        return committed.contains(voice_uuid);
    }));
    EXPECT_TRUE(in_sqlite(voice_uuid));
    EXPECT_EQ(http::request("GET", url + "/__mock/health").checked().at("voice_completed"), 1);
    auto media = result(sync->fetch_media_if_needed(voice_uuid, "user_audio"));
    ASSERT_FALSE(media.empty());
    auto uploaded = storage::read(media);
    EXPECT_NE(uploaded.find("ftyp"), std::string::npos);
    EXPECT_NE(uploaded.find("moov"), std::string::npos);
    auto image = result(chat->send_image(
        std::vector<std::byte>{std::byte{0x89}, std::byte{0x50}, std::byte{0x4e}, std::byte{0x47}}, "image/png"));
    EXPECT_TRUE(image.at("ok"));
    ASSERT_TRUE(eventually([&] {
        return in_sqlite(image.at("message_uuid"));
    }));
    chat->send_touch(std::string("head"));
    chat->send_typing(3);
    ASSERT_TRUE(eventually([&] {
        return touch_acks > 0;
    }));
    EXPECT_EQ(result(chat->prepare_call_switch("luotianyi")).at("type").get<std::string>(), "call.switch_ready");
    // 先释放测试自身的音频句柄，再验证 DSO 的物理卸载/降级。
    audio.reset();
    ASSERT_TRUE(manager.unload_module("audio")) << manager.last_error();
    EXPECT_FALSE(services.find<IAudioService>());
    EXPECT_TRUE(chat->chat_ready());
    const auto degraded = result(chat->send_text("没有声卡也能聊天"));
    EXPECT_TRUE(degraded.at("ok"));
    ASSERT_TRUE(eventually([&] {
        return in_sqlite(degraded.at("message_uuid"));
    }));
    ASSERT_TRUE(eventually([&] {
        return expressions >= 3;
    }));
    EXPECT_TRUE(chat->chat_ready());
    // 在聊天保持连接时重载，并验证新服务能接收 TTS。
    ASSERT_TRUE(manager.load_module({"audio", {}, agentluo::encode_module_config({{"backend", "virtual"}})}))
        << manager.last_error();
    audio = services.find<IAudioService>();
    result(chat->send_text("音频已恢复"));
    ASSERT_TRUE(eventually([&] {
        return !audio->captured_playback_bytes().empty();
    }));
    chat.reset();
    ASSERT_TRUE(manager.unload_module("chat_ws"));
    audio.reset();
    ASSERT_TRUE(manager.unload_module("audio"));
    sync.reset();
    ASSERT_TRUE(manager.unload_module("sync_sqlite"));
    auth.reset();
    ASSERT_TRUE(manager.unload_module("auth"));
}
TEST_F(ChatAudio, VirtualCaptureResampleFlushAndInputValidation) {
    EXPECT_EQ(audio->backend(), "virtual");
    auto pcm = sine();
    audio->start_recording(16000);
    audio->inject_input_pcm(pcm, 16000);
    EXPECT_EQ(audio->stop_recording(), pcm);
    auto wav = audio_format::wav(pcm, 16000, 1);
    storage::atomic_write(root / "input.wav", std::string(reinterpret_cast<const char*>(wav.data()), wav.size()));
    audio->start_recording(44100);
    audio->inject_input_wav((root / "input.wav").string());
    auto resampled = audio->stop_recording();
    EXPECT_NEAR(resampled.size(), 88200u, 4u);
    std::atomic<int> ended{};
    auto sub = bus.subscribe<LipSyncFrameEvent>([&](const auto& v) {
        if (v.rms == 0)
            ++ended;
    });
    audio->play_wav_bytes(wav);
    ASSERT_TRUE(eventually([&] {
        return ended > 0;
    }));
    audio->save_captured_playback_wav((root / "captured.wav").string());
    EXPECT_TRUE(std::filesystem::exists(root / "captured.wav"));
    audio->flush_playback();
    audio->play_pcm_stream_chunk("interrupt", pcm, 16000, 1, false);
    ASSERT_TRUE(eventually([&] {
        return !audio->captured_playback_bytes().empty();
    }));
    const auto before = audio->flush_count();
    audio->flush_playback();
    EXPECT_EQ(audio->flush_count(), before + 1);
    EXPECT_TRUE(audio->captured_playback_bytes().empty());
    std::this_thread::sleep_for(50ms);
    EXPECT_TRUE(audio->captured_playback_bytes().empty());
    audio->set_backend("virtual");
    EXPECT_EQ(audio->backend(), "virtual");
    EXPECT_TRUE(audio->captured_playback_bytes().empty());
    const auto old_ended = ended.load();
    std::vector<std::thread> producers;
    for (int i = 0; i < 4; ++i)
        producers.emplace_back([&, i] {
            audio->play_pcm_stream_chunk(
                "producer-" + std::to_string(i), std::span<const std::byte>(pcm).first(320), 16000, 1, true);
        });
    for (auto& producer : producers)
        producer.join();
    ASSERT_TRUE(eventually([&] {
        return ended >= old_ended + 4;
    }));
    EXPECT_EQ(audio->captured_playback_bytes().size(), 1280u);
    int capture_frames = 0;
    ASSERT_TRUE(audio->try_start_capture("probe", 16000, 1, [&](std::span<const std::byte>) {
        ++capture_frames;
        EXPECT_THROW(audio->stop_capture_for_owner("probe"), std::logic_error);
    }));
    audio->inject_input_pcm(std::span<const std::byte>(pcm).first(320), 16000);
    audio->stop_capture_for_owner("probe");
    EXPECT_EQ(capture_frames, 1);
    EXPECT_THROW(chat->send_text(std::string(20001, 'x')), std::length_error);
    EXPECT_THROW(chat->send_image(std::vector<std::byte>(6 * 1024 * 1024 + 1), "image/png"), std::length_error);
    EXPECT_THROW(chat->send_voice_pcm(std::vector<std::byte>(1600), 16000), std::length_error);
    EXPECT_THROW(services.find<IAudioCodecService>()->encode_pcm_to_m4a(std::vector<std::byte>(3), 16000, 1), std::invalid_argument);
}
TEST(ChatAck, SerializationExceptionReleasesRegistrationAndStaleIdentityCannotConfirm) {
    chat::detail::AckTracker tracker;
    std::mutex mutex;
    auto send = [&] {
        chat::detail::AckRegistration registration(tracker, mutex, "reuse", 1);
        return Json(std::string(1, static_cast<char>(0xff))).dump();
    };
    EXPECT_THROW(send(), Json::type_error);
    chat::detail::AckRegistration retry(tracker, mutex, "reuse", 2);
    std::lock_guard lock(mutex);
    tracker.accept("reuse", 1, {{"ok", true}});
    EXPECT_FALSE(retry.ready());
    tracker.accept("reuse", 2, {{"ok", true}});
    ASSERT_TRUE(retry.ready());
    EXPECT_TRUE(retry.take()->at("ok"));
}
TEST_F(ChatAudio, LateAckDuringBackoffCompletesWithoutRetransmission) {
    control({{"chat_drop_acks", 1}});
    const std::string id = "late-ack";
    auto attempts = [&] {
        return http::request("POST", url + "/__regression/chat", {{"attempts", id}}).checked().at("count").get<int>();
    };
    auto future = chat->send_text("delayed receipt", id);
    ASSERT_TRUE(eventually([&] {
        return attempts() == 1;
    }));
    ASSERT_EQ(future.wait_for(500ms), std::future_status::timeout);
    const Json ack{{"type", "server_ack"}, {"reply_to", id}, {"payload", {{"ok", true}}}};
    http::request("POST", url + "/__regression/chat", {{"frames", Json::array({ack})}}).checked();
    ASSERT_EQ(future.wait_for(800ms), std::future_status::ready);
    EXPECT_TRUE(future.get().at("ok"));
    EXPECT_EQ(attempts(), 1);
}
TEST_F(ChatAudio, DuplicateRetryableNacksDoNotConsumeBackoffOrMaskLateSuccess) {
    const std::string id = "retryable-then-success";
    std::atomic<int> nacks{};
    auto receipts = bus.subscribe<ServerAckEvent>([&](const auto& event) {
        if (event.reply_to == id && event.receipt.value("retryable", false))
            ++nacks;
    });
    control({{"chat_nacks", 1}, {"chat_nack_retryable", true}});
    auto future = chat->send_text("retryable", id);
    ASSERT_TRUE(eventually([&] { return nacks == 1; }));
    const Json nack{{"type", "server_ack"}, {"reply_to", id}, {"payload", {{"ok", false}, {"retryable", true}}}};
    http::request("POST", url + "/__regression/chat", {{"frame", nack}, {"repeat", 12}}).checked();
    ASSERT_TRUE(eventually([&] { return nacks == 13; }));
    ASSERT_EQ(future.wait_for(100ms), std::future_status::timeout);
    const Json ack{{"type", "server_ack"}, {"reply_to", id}, {"payload", {{"ok", true}, {"late", true}}}};
    http::request("POST", url + "/__regression/chat", {{"frames", Json::array({ack})}}).checked();
    ASSERT_EQ(future.wait_for(800ms), std::future_status::ready);
    EXPECT_TRUE(future.get().at("late"));
    EXPECT_EQ(http::request("POST", url + "/__regression/chat", {{"attempts", id}}).checked().at("count"), 1);
}
TEST_F(ChatAudio, StreamingTimestampIsStableAndChatResetPreservesCallPlayback) {
    std::mutex mutex;
    std::vector<double> timestamps;
    auto messages = bus.subscribe<ChatMessageReceivedEvent>([&](const auto& event) {
        if (event.message.uuid == "stream-ts") {
            std::lock_guard lock(mutex);
            timestamps.push_back(event.message.timestamp);
        }
    });
    for (int i = 0; i < 2; ++i) {
        Json payload{{"uuid", "stream-ts"}, {"text", "reply"}, {"packet_sequence", i}, {"is_final_package", i == 1}};
        if (i)
            payload["timestamp"] = 12;
        Json frame{{"type", "agent_message"}, {"payload", payload}};
        http::request("POST", url + "/__regression/chat", {{"frames", Json::array({frame})}}).checked();
        ASSERT_TRUE(eventually([&] {
            std::lock_guard lock(mutex);
            return timestamps.size() == static_cast<std::size_t>(i + 1);
        }));
    }
    {
        std::lock_guard lock(mutex);
        EXPECT_GT(timestamps.front(), 12);
        EXPECT_EQ(timestamps.front(), timestamps.back());
    }
    auto pcm = sine();
    audio->play_pcm_stream_chunk("call:47", pcm, 16000, 1, false);
    ASSERT_TRUE(eventually([&] {
        return audio->captured_playback_bytes() == pcm;
    }));
    chat->disconnect();
    chat->connect();
    ASSERT_TRUE(eventually([&] {
        return chat->chat_ready();
    }));
    EXPECT_EQ(audio->captured_playback_bytes(), pcm);
    audio->cancel_playback_stream("call:47");
}
TEST_F(ChatAudio, MediaValidationAndServerTimestampMapping) {
    Json image{{"mime_type", "audio/mp4"}, {"image_base64", "AQ=="}};
    EXPECT_THROW(chat->send_image(image, "image"), std::invalid_argument);
    image["mime_type"] = "image/png";
    image["image_base64"] = std::string(8 * 1024 * 1024 + 4, '!');
    EXPECT_THROW(chat->send_image(std::move(image), "image"), std::length_error);
    Json chunk{
        {"phase", "chunk"}, {"upload_id", "upload"}, {"chunk_index", 0}, {"audio_base64", std::string(65540, '!')}};
    EXPECT_THROW(chat->send_voice(std::move(chunk), "voice"), std::length_error);
    Json body{{"uuid", "server"},
              {"timestamp", "1970-01-01T01:00:01.25+01:00"},
              {"media", Json::array({Json{{"download_url", "/voice"}}})}};
    const auto item = chat::detail::wire::item(body, "epoch");
    EXPECT_DOUBLE_EQ(item.timestamp, 1.25);
    ASSERT_EQ(item.media_refs.size(), 1u);
    EXPECT_EQ(item.media_refs.front().download_url, "/voice");
}
TEST_F(ChatAudio, AckTimeoutNackDedupAndReconnect) {
    std::atomic<int> expressions{}, disconnections{}, ready_events{};
    auto e = bus.subscribe<ExpressionEvent>([&](const auto& v) {
        if (v.expression == "微笑脸")
            ++expressions;
    });
    auto c = bus.subscribe<ConnectionStateEvent>([&](const auto& v) {
        if (v.state == "disconnected")
            ++disconnections;
        if (v.state == "chat.ready")
            ++ready_events;
    });
    control({{"chat_nacks", 1}, {"chat_nack_retryable", true}, {"chat_duplicate_packets", true}});
    auto retried = result(chat->send_text("retry"));
    EXPECT_TRUE(retried.at("ok"));
    ASSERT_TRUE(eventually([&] {
        return expressions == 1;
    }));
    control({{"chat_drop_acks", 1}});
    auto timeout = result(chat->send_text("timeout"));
    EXPECT_TRUE(timeout.at("ok"));
    ASSERT_TRUE(eventually([&] {
        return expressions == 2;
    }));
    control({{"chat_nacks", 1}, {"chat_nack_retryable", false}});
    EXPECT_THROW(result(chat->send_text("permanent rejection")), ProtocolError);
    auto pending = result(sync->list_pending());
    EXPECT_TRUE(std::all_of(pending.begin(), pending.end(), [](const auto& p) {
        return !p.receipt.is_null();
    }));
    control({{"disconnect_chat", true}});
    ASSERT_TRUE(eventually([&] {
        return disconnections > 0;
    }));
    ASSERT_TRUE(eventually(
        [&] {
            return ready_events > 0 && chat->chat_ready();
        },
        12000ms));
    EXPECT_TRUE(result(chat->send_text("reconnected")).at("ok"));
    chat.reset();
    ASSERT_TRUE(manager.unload_module("chat_ws"));
}
TEST_F(ChatAudio, HeartbeatTypingThrottleAndAuthenticationRefreshFailure) {
    chat->send_typing(1);
    chat->send_typing(2);
    chat->send_typing(3);
    ASSERT_TRUE(eventually([&] {
        return http::request("GET", url + "/__mock/health").checked().at("chat_typing").get<int>() == 1;
    }));
    ASSERT_TRUE(eventually(
        [&] {
            return http::request("GET", url + "/__mock/health").checked().at("chat_pings").get<int>() > 0;
        },
        12000ms));
    const auto before =
        http::request("GET", url + "/__mock/health").checked().at("requests").value("/auth/auto_login", 0);
    std::atomic<int> ready{}, failed{};
    auto c = bus.subscribe<ConnectionStateEvent>([&](const auto& v) {
        if (v.state == "chat.ready")
            ++ready;
    });
    auto a = bus.subscribe<SystemAlertEvent>([&](const auto& v) {
        if (v.code == "CHAT_AUTH_FAILED")
            ++failed;
    });
    control({{"chat_auth_errors", 1}, {"disconnect_chat", true}});
    ASSERT_TRUE(eventually(
        [&] {
            return ready > 0 && chat->chat_ready();
        },
        15000ms));
    EXPECT_EQ(http::request("GET", url + "/__mock/health").checked().at("requests").value("/auth/auto_login", 0),
              before + 1);
    http::request("POST", url + "/__mock/require_agreement", {{"required", true}, {"version", "chataudio-new-terms"}})
        .checked();
    control({{"chat_auth_errors", 1}, {"disconnect_chat", true}});
    ASSERT_TRUE(eventually(
        [&] {
            return failed > 0;
        },
        12000ms));
    EXPECT_FALSE(chat->chat_ready());
    EXPECT_THROW(result(chat->send_text("requires login")), std::runtime_error);
    chat.reset();
    ASSERT_TRUE(manager.unload_module("chat_ws"));
}

TEST_F(ChatAudio, AccountSwitchCancelsQueuedMessagesAndPreservesOwnedPending) {
    chat->disconnect();
    ASSERT_TRUE(eventually([&] {
        return !chat->chat_ready();
    }));
    auto old = chat->send_text("private-account-a", std::string("switch-old"));
    auto queued = chat->send_text("queued-account-a", std::string("switch-queued"));
    ASSERT_TRUE(eventually([&] {
        const auto requests = result(sync->list_pending());
        return std::any_of(requests.begin(), requests.end(), [](const auto& request) {
            return request.request_id == "switch-old";
        });
    }));
    const auto old_token = auth->tokens()->message_token;
    result(auth->login(auth->server_url(), "account-b", "password"));
    // result() 的 15 秒超时也会抛 runtime_error；先验证 future 真正被身份切换取消。
    ASSERT_EQ(old.wait_for(2s), std::future_status::ready);
    ASSERT_EQ(queued.wait_for(2s), std::future_status::ready);
    EXPECT_THROW(result(std::move(old)), std::runtime_error);
    EXPECT_THROW(result(std::move(queued)), std::runtime_error);
    EXPECT_THROW(auth->refresh_message_token(old_token).get(), std::runtime_error);
    chat->connect();
    ASSERT_TRUE(eventually(
        [&] {
            return chat->chat_ready();
        },
        12000ms));
    result(chat->send_text("account-b-only", std::string("switch-new")));
    for (const auto& item : result(sync->cached_history(0, 100))) {
        EXPECT_NE(item.text, "private-account-a");
        EXPECT_NE(item.text, "queued-account-a");
    }
    auto requests = result(sync->list_pending());
    EXPECT_TRUE(std::none_of(requests.begin(), requests.end(), [](const auto& request) {
        return request.request_id == "switch-old" || request.request_id == "switch-queued";
    }));
    auth->logout();
    EXPECT_FALSE(chat->chat_ready());
    EXPECT_FALSE(auth->tokens());
    auto relogin = auth->login(auth->server_url(), "dev", "password");
    result(std::move(relogin));
    requests = result(sync->list_pending());
    const auto pending = std::find_if(requests.begin(), requests.end(), [](const auto& request) {
        return request.request_id == "switch-old";
    });
    ASSERT_NE(pending, requests.end());
    EXPECT_EQ(pending->body.at("_auth_owner").at("user"), Json("dev"));
}

TEST_F(ChatAudio, ColdCredentialsRecoverPendingAfterAuthenticationReady) {
    chat.reset();
    ASSERT_TRUE(manager.unload_module("chat_ws"));
    const auto state = result(sync->synchronize());
    const auto epoch = state.at("history_epoch").get<std::string>();
    const auto created =
        std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::system_clock::now().time_since_epoch())
            .count();
    const Json frame{{"type", "user_text"},
                     {"client_msg_id", "cold-pending"},
                     {"client_created_at_ms", created},
                     {"_auth_owner", {{"server", url}, {"user", "dev"}}},
                     {"payload", {{"text", "cold-recovered"}, {"history_epoch", epoch}, {"is_proactive", false}}}};
    result(sync->put_pending({"cold-pending", epoch, frame, nullptr}));
    sync.reset();
    ASSERT_TRUE(manager.unload_module("sync_sqlite"));
    auth.reset();
    ASSERT_TRUE(manager.unload_module("auth"));
    ASSERT_TRUE(manager.load_module(
        {"auth",
         {},
         agentluo::encode_module_config(
             {{"server_url", url}, {"data_dir", (root / "auth").string()}, {"timeout_ms", 2000}})}));
    auth = services.find<IAuthService>();
    ASSERT_TRUE(auth);
    ASSERT_FALSE(auth->tokens());
    ASSERT_TRUE(manager.load_module(
        {"sync_sqlite",
         {},
         agentluo::encode_module_config({{"data_dir", (root / "cache").string()}, {"timeout_ms", 2000}})}));
    sync = services.find<ISyncService>();
    // Cold sync construction must remain lazy. Missing credentials are reported
    // by the operation's future, without opening a cache or throwing at submission.
    std::future<std::vector<PendingRequest>> unauthenticated;
    EXPECT_NO_THROW(unauthenticated = sync->list_pending());
    ASSERT_TRUE(unauthenticated.valid());
    EXPECT_THROW(unauthenticated.get(), std::runtime_error);
    std::atomic<int> connecting{}, ready{}, auth_failures{}, cold_acks{};
    auto connections = bus.subscribe<ConnectionStateEvent>([&](const auto& value) {
        if (value.channel != "chat")
            return;
        if (value.state == "connecting")
            ++connecting;
        if (value.state == "chat.ready")
            ++ready;
    });
    auto failures = bus.subscribe<SystemAlertEvent>([&](const auto& value) {
        if (value.code == "CHAT_AUTH_FAILED")
            ++auth_failures;
    });
    auto acknowledgements = bus.subscribe<ServerAckEvent>([&](const auto& value) {
        if (value.reply_to == "cold-pending")
            ++cold_acks;
    });
    const auto before_auto_login =
        http::request("GET", url + "/__mock/health").checked().at("requests").value("/auth/auto_login", 0);
    ASSERT_TRUE(manager.load_module({"chat_ws", {}, agentluo::encode_module_config({{"ack_timeout_ms", 300}})}));
    chat = services.find<IChatService>();
    ASSERT_TRUE(eventually(
        [&] {
            return chat->chat_ready();
        },
        12000ms));
    ASSERT_TRUE(eventually([&] {
        const auto requests = result(sync->list_pending());
        return std::any_of(requests.begin(), requests.end(), [](const auto& request) {
            return request.request_id == "cold-pending" && !request.receipt.is_null();
        });
    }));
    // Keep completed results leased while recovery and the UI issue more queries.
    // The default 9 MiB pending limit must not be reserved for each tiny snapshot.
    auto retained_pending = sync->list_pending().share();
    ASSERT_EQ(retained_pending.wait_for(3s), std::future_status::ready);
    ASSERT_NO_THROW(retained_pending.get());
    auto concurrent_pending = sync->list_pending().share();
    ASSERT_EQ(concurrent_pending.wait_for(3s), std::future_status::ready);
    ASSERT_NO_THROW(concurrent_pending.get());
    EXPECT_EQ(retained_pending.get().size(), concurrent_pending.get().size());
    const auto first = result(sync->list_pending());
    ASSERT_TRUE(eventually([&] {
        return cold_acks == 1 && ready > 0;
    }));
    EXPECT_EQ(http::request("GET", url + "/__mock/health").checked().at("requests").value("/auth/auto_login", 0),
              before_auto_login + 1);
    // 冷启动消耗过的刷新机会必须由有效 ready 清除；后续拒绝仍允许刷新一次。
    const auto before_refresh_ready = ready.load();
    control({{"chat_auth_errors", 1}, {"disconnect_chat", true}});
    ASSERT_TRUE(eventually(
        [&] {
            return http::request("GET", url + "/__mock/health").checked().at("requests").value("/auth/auto_login", 0) >=
                   before_auto_login + 2;
        },
        12000ms))
        << http::request("GET", url + "/__mock/health").checked().dump();
    ASSERT_TRUE(eventually(
        [&] {
            return ready > before_refresh_ready && chat->chat_ready();
        },
        12000ms))
        << "ready=" << ready.load() << " connecting=" << connecting.load()
        << " health=" << http::request("GET", url + "/__mock/health").checked().dump();
    EXPECT_EQ(auth_failures, 0);
    EXPECT_EQ(cold_acks, 1);
    EXPECT_EQ(http::request("GET", url + "/__mock/health").checked().at("requests").value("/auth/auto_login", 0),
              before_auto_login + 2);
    for (int attempt = 0; attempt < 3; ++attempt) {
        const auto previous_connecting = connecting.load();
        const auto previous_ready = ready.load();
        // 不在两次调用间等待：重连请求不能被 desired_ 的 false -> true 覆盖。
        chat->disconnect();
        EXPECT_FALSE(chat->chat_ready());
        chat->connect();
        ASSERT_TRUE(eventually(
            [&] {
                return connecting > previous_connecting && ready > previous_ready && chat->chat_ready();
            },
            12000ms));
        EXPECT_EQ(result(sync->list_pending()).size(), first.size());
    }
    EXPECT_EQ(cold_acks, 1);
    EXPECT_EQ(auth_failures, 0);
    EXPECT_EQ(http::request("GET", url + "/__mock/health").checked().at("requests").value("/auth/auto_login", 0),
              before_auto_login + 2);
}

TEST_F(ChatAudio, AuthenticationRejectedAfterRefreshStopsUntilExplicitReconnect) {
    const auto before =
        http::request("GET", url + "/__mock/health").checked().at("requests").value("/auth/auto_login", 0);
    std::atomic<int> failures{};
    auto alerts = bus.subscribe<SystemAlertEvent>([&](const auto& value) {
        if (value.code == "CHAT_AUTH_FAILED")
            ++failures;
    });
    control({{"chat_auth_errors", 2}, {"disconnect_chat", true}});
    ASSERT_TRUE(eventually(
        [&] {
            return failures > 0;
        },
        12000ms));
    EXPECT_EQ(failures, 1);
    EXPECT_FALSE(chat->chat_ready());
    EXPECT_EQ(http::request("GET", url + "/__mock/health").checked().at("requests").value("/auth/auto_login", 0),
              before + 1);
    chat->connect();
    ASSERT_TRUE(eventually(
        [&] {
            return chat->chat_ready();
        },
        12000ms));
    EXPECT_EQ(http::request("GET", url + "/__mock/health").checked().at("requests").value("/auth/auto_login", 0),
              before + 1);
}
}
