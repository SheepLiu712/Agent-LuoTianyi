/**
 * 依赖通话、音频和本地 IPC 模块测试夹具，验证帧序列、恢复重放和 NDJSON RPC。
 */
#include "mod_call/mailbox.hpp"
#include "mod_call/stream_history.hpp"
#include "mod_call/wire.hpp"
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/audio.hpp>
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/call.hpp>
#include <agentluo/contracts/call_audio_frame.hpp>
#include <agentluo/contracts/chat.hpp>
#include <agentluo/contracts/json.hpp>
#include <agentluo/contracts/live2d.hpp>
#include <agentluo/contracts/sync.hpp>
#include <agentluo/contracts/system.hpp>
#include <agentluo/kernel/module_manager.hpp>
#include <agentluo/support/audio_format.hpp>
#include <agentluo/support/http_client.hpp>
#include <agentluo/support/module_config.hpp>
#include <agentluo/support/module_manifest_json.hpp>
#include <agentluo/support/storage_utils.hpp>
#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <control/control_provider.hpp>
#include <csignal>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <filesystem>
#include <future>
#include <gtest/gtest.h>
#include <iostream>
#include <mutex>
#include <numbers>
#include <span>
#include <stdexcept>
#include <string>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <thread>
#include <unistd.h>
#include <utility>
#include <vector>

namespace {
using namespace agentluo;
using namespace std::chrono_literals;
const char* call_regression_mock = R"PY(
import asyncio, json, runpy, struct, sys
from aiohttp import WSMsgType
from aiohttp import web
scope = runpy.run_path(sys.argv[1], run_name="call_regression_mock")
state = scope["STATE"]
resume_delay = 0
held_switches = []
hold_switch = False
received_pcm = {}
original_receive = web.WebSocketResponse.receive
async def receive(ws, *args, **kwargs):
    message = await original_receive(ws, *args, **kwargs)
    if message.type == WSMsgType.BINARY:
        for call_id, call in list(state.calls.items()):
            if call.get("ws") is ws and len(message.data) >= 15:
                pcm = received_pcm.setdefault(call_id, bytearray())
                if len(pcm) + len(message.data) - 15 <= 512 * 1024:
                    pcm.extend(message.data[15:])
                break
    return message
web.WebSocketResponse.receive = receive
original_send_json = web.WebSocketResponse.send_json
async def send_json(ws, data, *args, **kwargs):
    if data.get("type") == "call.switch_ready" and hold_switch:
        held_switches.append((ws, data))
        return
    if data.get("type") == "call.resumed":
        await asyncio.sleep(resume_delay)
    return await original_send_json(ws, data, *args, **kwargs)
web.WebSocketResponse.send_json = send_json
async def regression(request):
    global resume_delay, hold_switch
    options = await request.json()
    if "hold_switch" in options:
        hold_switch = options["hold_switch"]
        if not hold_switch:
            for ws, data in held_switches:
                await original_send_json(ws, data)
            held_switches.clear()
        return web.json_response({"waiting": len(held_switches)})
    if options.get("read_pcm"):
        return web.json_response({key:value.hex() for key,value in received_pcm.items()})
    resume_delay = options.get("resume_delay", resume_delay)
    for call_id, call in list(state.calls.items()):
        ws = call.get("ws")
        if ws is None or ws.closed or not call.get("active"):
            continue
        for name in options.get("states", []):
            call["seq"] += 1
            await ws.send_json({"protocol":"call.v1", "type":"call.state", "call_id":call_id,
                                "seq":call["seq"], "state":name})
        if options.get("oversized_header"):
            # 只有超限长度头，没有载荷；必须由 IX 在分配/等待全帧之前拒绝。
            ws._writer.transport.write(struct.pack("!BBH", 0x82, 126, 16400))
            continue
        if options.get("disconnect"):
            await ws.close()
            continue
        if options.get("flood_acks"):
            wire = json.dumps({"protocol":"call.v1", "type":"ack", "call_id":call_id,
                               "ack_seq":call["client_seq"]})
            # Retain ordered tail frames even if bounded ingress closes before
            # they can be delivered. Resume must replay these from the cursor.
            call["stream_id"] += 1
            stream = call["stream_id"]
            call["seq"] += 1
            tail_start = json.dumps({"protocol":"call.v1", "type":"audio.stream_started", "call_id":call_id,
                                    "seq":call["seq"], "stream_id":stream, "response_id":"overflow-tail",
                                    "audio_route":"CALL", "encoding":"pcm_s16le", "sample_rate":24000, "channels":1})
            call["replay"].append((call["seq"], tail_start))
            call["seq"] += 1
            tail_audio = scope["frame"](stream, call["seq"], bytes(2))
            call["replay"].append((call["seq"], tail_audio))
            try:
                for _ in range(options["flood_acks"]):
                    await ws.send_str(wire)
                await ws.send_str(tail_start)
                await ws.send_bytes(tail_audio)
            except ConnectionResetError:
                pass
        if options.get("stop_before_start"):
            call["stream_id"] += 1
            stream = call["stream_id"]
            first = call["seq"] + 1
            call["seq"] += 3
            await ws.send_json({"protocol":"call.v1", "type":"playback.stop", "call_id":call_id,
                               "seq":call["seq"], "stream_id":stream, "response_id":"early-stop",
                               "retire_server_seq":{"from":first+1,"through":first+1}, "reason":"user_interrupted"})
            await ws.send_json({"protocol":"call.v1", "type":"audio.stream_started", "call_id":call_id,
                               "seq":first, "stream_id":stream, "response_id":"early-stop",
                               "audio_route":"CALL", "encoding":"pcm_s16le", "sample_rate":24000, "channels":1})
        for _ in range(options.get("streams", 0)):
            call["stream_id"] += options.get("stream_step", 1)
            stream = call["stream_id"]
            call["seq"] += 1
            value = {"protocol":"call.v1", "type":"audio.stream_started", "call_id":call_id,
                     "seq":call["seq"], "stream_id":stream, "response_id":"response-"+str(stream),
                     "audio_route":"CALL", "encoding":"pcm_s16le", "sample_rate":24000, "channels":1}
            wire = json.dumps(value)
            call["replay"].append((call["seq"], wire))
            await ws.send_str(wire)
            call["seq"] += 1
            wire = scope["frame"](stream, call["seq"], bytes(options.get("pcm_bytes", 2)))
            call["replay"].append((call["seq"], wire))
            await ws.send_bytes(wire)
        if options.get("stale_audio"):
            call["seq"] += 1
            wire = scope["frame"](options.get("stale_id", 1), call["seq"], bytes(2))
            call["replay"].append((call["seq"], wire))
            await ws.send_bytes(wire)
        if options.get("reuse_stream"):
            call["seq"] += 1
            await ws.send_json({"protocol":"call.v1", "type":"audio.stream_started", "call_id":call_id,
                               "seq":call["seq"], "stream_id":options.get("stale_id", 1), "response_id":"reused",
                               "audio_route":"CALL", "encoding":"pcm_s16le", "sample_rate":24000, "channels":1})
    return web.json_response({"ok":True, "connected":any(
        call.get("ws") is not None and not call["ws"].closed for call in state.calls.values())})
original_create = scope["create_app"]
def create_app():
    app = original_create()
    app.router.add_post("/__regression/call", regression)
    return app
scope["main"].__globals__["create_app"] = create_app
sys.argv = [sys.argv[1]] + sys.argv[2:]
scope["main"]()
)PY";

TEST(CallMailbox, NetworkCountBoundPreservesFifoAndSealsOverflowGeneration) {
    using Mailbox = call::detail::Mailbox;
    Mailbox mailbox;
    mailbox.begin_connection(7);
    for (std::size_t i = 0; i < Mailbox::kNetworkCount; ++i)
        ASSERT_EQ(mailbox.network(7, std::to_string(i), i % 2), Mailbox::Admission::Accepted);
    EXPECT_EQ(mailbox.network(7, "overflow", false), Mailbox::Admission::Overflow);
    for (int i = 0; i < 10000; ++i) {
        EXPECT_EQ(mailbox.network(7, "sealed", false), Mailbox::Admission::Ignored);
        mailbox.disconnected(7);
    }
    for (std::size_t i = 0; i < Mailbox::kNetworkCount; ++i) {
        auto work = mailbox.try_take();
        ASSERT_TRUE(work);
        EXPECT_EQ(work->kind, Mailbox::Kind::Network);
        EXPECT_EQ(work->text, std::to_string(i));
        EXPECT_EQ(work->binary, static_cast<bool>(i % 2));
    }
    auto work = mailbox.try_take();
    ASSERT_TRUE(work);
    EXPECT_EQ(work->kind, Mailbox::Kind::Disconnect);
    EXPECT_EQ(work->generation, 7u);
    EXPECT_TRUE(work->overflow);
    EXPECT_FALSE(mailbox.try_take());
    EXPECT_EQ(mailbox.network(7, "still sealed", false), Mailbox::Admission::Ignored);
    mailbox.begin_connection(8);
    mailbox.disconnected(7, true);
    EXPECT_EQ(mailbox.network(7, "stale", false), Mailbox::Admission::Ignored);
    EXPECT_EQ(mailbox.network(8, "new", false), Mailbox::Admission::Accepted);
    work = mailbox.try_take();
    ASSERT_TRUE(work);
    EXPECT_EQ(work->text, "new");
    EXPECT_FALSE(mailbox.try_take());
}
TEST(CallTransport, SendBudgetIncludesFrameHeaderAndRejectsOversizeBeforeIxAllocation) {
    EXPECT_TRUE(call::detail::socket_has_room(0, call::detail::kAudioFrameBytes));
    EXPECT_TRUE(call::detail::socket_has_room(call::detail::kSocketBufferedBytes - call::detail::kAudioFrameBytes - 14,
                                              call::detail::kAudioFrameBytes));
    EXPECT_FALSE(call::detail::socket_has_room(call::detail::kSocketBufferedBytes - call::detail::kAudioFrameBytes - 13,
                                               call::detail::kAudioFrameBytes));
    EXPECT_FALSE(call::detail::socket_has_room(call::detail::kSocketBufferedBytes, 1));
    EXPECT_FALSE(call::detail::socket_has_room(SIZE_MAX, 1));
    EXPECT_FALSE(call::detail::socket_has_room(0, call::detail::kAudioFrameBytes + 1));
}
TEST(CallMailbox, NetworkByteBoundAndConnectionResetReleaseBudget) {
    using Mailbox = call::detail::Mailbox;
    Mailbox mailbox;
    mailbox.begin_connection(1);
    const std::string wire(16384, 'x');
    for (std::size_t i = 0; i < Mailbox::kNetworkBytes / wire.size(); ++i)
        ASSERT_EQ(mailbox.network(1, wire, true), Mailbox::Admission::Accepted);
    EXPECT_EQ(mailbox.network(1, "x", false), Mailbox::Admission::Overflow);
    mailbox.begin_connection(2);
    // Discarding the previous generation must return all byte capacity.
    for (std::size_t i = 0; i < Mailbox::kNetworkBytes / wire.size(); ++i)
        ASSERT_EQ(mailbox.network(2, wire, true), Mailbox::Admission::Accepted);
    auto first = mailbox.try_take();
    ASSERT_TRUE(first);
    EXPECT_EQ(first->generation, 2u);
    EXPECT_EQ(mailbox.network(2, wire, true), Mailbox::Admission::Accepted);
    EXPECT_EQ(mailbox.network(2, "x", false), Mailbox::Admission::Overflow);
}
TEST(CallMailbox, CloseErrorAndUplinkNotificationsCoalesceByConnectionGeneration) {
    using Mailbox = call::detail::Mailbox;
    Mailbox mailbox;
    mailbox.begin_connection(10);
    ASSERT_EQ(mailbox.network(10, "last accepted frame", false), Mailbox::Admission::Accepted);
    for (int i = 0; i < 10000; ++i)
        mailbox.disconnected(10);
    auto frame = mailbox.try_take();
    ASSERT_TRUE(frame);
    EXPECT_EQ(frame->kind, Mailbox::Kind::Network);
    auto close = mailbox.try_take();
    ASSERT_TRUE(close);
    EXPECT_EQ(close->kind, Mailbox::Kind::Disconnect);
    EXPECT_FALSE(close->overflow);
    mailbox.disconnected(10);
    EXPECT_FALSE(mailbox.try_take());
    mailbox.begin_connection(11);
    mailbox.disconnected(10);
    mailbox.uplink_error(10);
    EXPECT_FALSE(mailbox.try_take());
    for (int i = 0; i < 10000; ++i)
        mailbox.uplink_error(11);
    auto uplink = mailbox.try_take();
    ASSERT_TRUE(uplink);
    EXPECT_EQ(uplink->kind, Mailbox::Kind::UplinkError);
    EXPECT_EQ(uplink->generation, 11u);
    EXPECT_FALSE(mailbox.try_take());
    mailbox.uplink_error(11);
    mailbox.begin_connection(12);
    EXPECT_FALSE(mailbox.try_take());
}
TEST(CallMailbox, CaptureWakeCoalescesScreensGenerationAndAllowsNetworkAndReentry) {
    using Mailbox = call::detail::Mailbox;
    Mailbox mailbox;
    mailbox.begin_connection(1);
    for (int i = 0; i < 10000; ++i)
        mailbox.capture_ready(1);
    ASSERT_EQ(mailbox.network(1, "ack", false), Mailbox::Admission::Accepted);
    auto work = mailbox.try_take();
    ASSERT_TRUE(work);
    EXPECT_EQ(work->kind, Mailbox::Kind::Capture);
    EXPECT_EQ(work->generation, 1u);
    // Simulate an inline subscriber scheduling more capture and control work.
    mailbox.capture_ready(1);
    ASSERT_TRUE(mailbox.control(Mailbox::Action::Mute));
    work = mailbox.try_take();
    ASSERT_TRUE(work);
    EXPECT_EQ(work->kind, Mailbox::Kind::Control);
    work = mailbox.try_take();
    ASSERT_TRUE(work);
    EXPECT_EQ(work->kind, Mailbox::Kind::Network);
    work = mailbox.try_take();
    ASSERT_TRUE(work);
    EXPECT_EQ(work->kind, Mailbox::Kind::Capture);
    EXPECT_FALSE(mailbox.try_take());
    mailbox.capture_ready(1);
    mailbox.begin_connection(2);
    mailbox.capture_ready(1);
    EXPECT_FALSE(mailbox.try_take());
    mailbox.capture_ready(2);
    mailbox.stop();
    mailbox.capture_ready(2);
    EXPECT_FALSE(mailbox.try_take());
}
TEST(CallMailbox, CompletionIdsAreStrictUint32AndDeduplicatedAtActiveLimit) {
    using Mailbox = call::detail::Mailbox;
    for (auto id : {"",
                    "chat:1",
                    "call:",
                    "call:0",
                    "call:-1",
                    "call:+1",
                    "call: 1",
                    "call:1junk",
                    "call:4294967296",
                    "call:99999999999999999999999999999"})
        EXPECT_FALSE(call::detail::completion_id(id)) << id;
    EXPECT_EQ(call::detail::completion_id("call:4294967295"), UINT32_MAX);
    Mailbox mailbox;
    for (std::uint32_t stream = 1; stream <= Mailbox::kCompletionCount; ++stream)
        ASSERT_TRUE(mailbox.completion(stream));
    // A duplicate at capacity consumes neither another slot nor an overflow flag.
    for (int i = 0; i < 20000; ++i)
        ASSERT_TRUE(mailbox.completion(8192));
    for (std::uint32_t stream = 1; stream <= Mailbox::kCompletionCount; ++stream) {
        auto work = mailbox.try_take();
        ASSERT_TRUE(work);
        EXPECT_EQ(work->kind, Mailbox::Kind::Completion);
        EXPECT_EQ(work->stream, stream);
    }
    EXPECT_FALSE(mailbox.try_take());
    for (std::uint32_t stream = 1; stream <= Mailbox::kCompletionCount; ++stream)
        ASSERT_TRUE(mailbox.completion(stream));
    EXPECT_FALSE(mailbox.completion(8193));
    auto overflow = mailbox.try_take();
    ASSERT_TRUE(overflow);
    EXPECT_EQ(overflow->kind, Mailbox::Kind::CompletionOverflow);
    mailbox.clear_completions();
    EXPECT_FALSE(mailbox.try_take());
}
TEST(CallMailbox, FullControlQueueCannotDisplaceHangupAndTimersCoalesce) {
    using Mailbox = call::detail::Mailbox;
    Mailbox mailbox;
    for (std::size_t i = 0; i < Mailbox::kControlCount; ++i)
        ASSERT_TRUE(mailbox.control(Mailbox::Action::Mute, {}, i % 2));
    for (int i = 0; i < 10000; ++i) {
        EXPECT_FALSE(mailbox.control(Mailbox::Action::Resume, "full"));
        mailbox.tick();
    }
    mailbox.hangup("must survive");
    mailbox.hangup("duplicate must not overwrite");
    std::size_t controls{}, timers{}, alerts{}, hangups{};
    while (auto work = mailbox.try_take()) {
        if (work->kind == Mailbox::Kind::Control)
            ++controls;
        else if (work->kind == Mailbox::Kind::Timer)
            ++timers;
        else if (work->kind == Mailbox::Kind::ControlOverflow)
            ++alerts;
        else if (work->kind == Mailbox::Kind::Hangup) {
            ++hangups;
            EXPECT_EQ(controls, Mailbox::kControlCount);
            EXPECT_EQ(work->text, "must survive");
        } else
            ADD_FAILURE() << "unexpected mailbox work";
    }
    EXPECT_EQ(controls, Mailbox::kControlCount);
    EXPECT_EQ(timers, 1u);
    EXPECT_EQ(alerts, 1u);
    EXPECT_EQ(hangups, 1u);
    mailbox.hangup(std::string(Mailbox::kControlBytes, 'x'));
    auto hangup = mailbox.try_take();
    ASSERT_TRUE(hangup);
    EXPECT_EQ(hangup->text.size(), Mailbox::kHangupBytes);
    EXPECT_FALSE(mailbox.control(Mailbox::Action::Start, std::string(Mailbox::kControlBytes, 'x')));
}
TEST(CallMailbox, ControlByteBoundAndContinuousControlsAllowNetworkProgress) {
    using Mailbox = call::detail::Mailbox;
    Mailbox mailbox;
    mailbox.begin_connection(1);
    const auto bytes = Mailbox::kControlBytes / 2 - sizeof(Mailbox::Work) - 1;
    ASSERT_TRUE(mailbox.control(Mailbox::Action::Resume, std::string(bytes, 'a')));
    ASSERT_TRUE(mailbox.control(Mailbox::Action::Resume, std::string(bytes, 'b')));
    EXPECT_FALSE(mailbox.control(Mailbox::Action::Mute));
    while (mailbox.try_take()) {
    }
    for (int i = 0; i < 4; ++i)
        ASSERT_TRUE(mailbox.control(Mailbox::Action::Mute));
    ASSERT_EQ(mailbox.network(1, "progress", false), Mailbox::Admission::Accepted);
    for (int i = 0; i < 4; ++i) {
        auto work = mailbox.try_take();
        ASSERT_TRUE(work);
        EXPECT_EQ(work->kind, Mailbox::Kind::Control);
        ASSERT_TRUE(mailbox.control(Mailbox::Action::Mute));
    }
    auto network = mailbox.try_take();
    ASSERT_TRUE(network);
    EXPECT_EQ(network->kind, Mailbox::Kind::Network);
    EXPECT_EQ(network->text, "progress");
}
TEST(CallMailbox, ReentrantCompletionAndContinuousControlsAllowBothDataLanesProgress) {
    using Mailbox = call::detail::Mailbox;
    Mailbox mailbox;
    mailbox.begin_connection(1);
    for (std::uint32_t stream = 1; stream <= 8; ++stream) {
        ASSERT_EQ(mailbox.network(1, std::to_string(stream), true), Mailbox::Admission::Accepted);
        ASSERT_TRUE(mailbox.control(Mailbox::Action::Mute));
    }
    std::size_t frames{}, completions{};
    for (int i = 0; i < 120 && (frames < 8 || completions < 8); ++i) {
        auto work = mailbox.try_take();
        ASSERT_TRUE(work);
        if (work->kind == Mailbox::Kind::Network) {
            ++frames;
            // Simulate play_pcm_stream_chunk publishing completion inline in
            // the consumer's own call stack. No mailbox lock may remain held.
            ASSERT_TRUE(mailbox.completion(static_cast<std::uint32_t>(frames)));
        } else if (work->kind == Mailbox::Kind::Completion)
            ++completions;
        else {
            ASSERT_EQ(work->kind, Mailbox::Kind::Control);
            ASSERT_TRUE(mailbox.control(Mailbox::Action::Mute));
        }
    }
    EXPECT_EQ(frames, 8u);
    EXPECT_EQ(completions, 8u);
}
TEST(CallMailbox, StopWakesConsumerAndRejectsAllProducers) {
    using Mailbox = call::detail::Mailbox;
    Mailbox mailbox;
    auto waiting = std::async(std::launch::async, [&] {
        return mailbox.wait();
    });
    mailbox.stop();
    ASSERT_EQ(waiting.wait_for(1s), std::future_status::ready);
    EXPECT_FALSE(waiting.get());
    EXPECT_EQ(mailbox.network(0, "after stop", false), Mailbox::Admission::Ignored);
    EXPECT_FALSE(mailbox.control(Mailbox::Action::Start, "after stop"));
    EXPECT_FALSE(mailbox.completion(1));
    mailbox.hangup("after stop");
    mailbox.tick();
    mailbox.disconnected(0);
    mailbox.uplink_error(0);
    EXPECT_FALSE(mailbox.try_take());
    EXPECT_FALSE(mailbox.wait());
    Mailbox pending;
    pending.begin_connection(1);
    ASSERT_EQ(pending.network(1, "cancel pending network", false), Mailbox::Admission::Accepted);
    ASSERT_TRUE(pending.control(Mailbox::Action::Start, "cancel pending control"));
    ASSERT_TRUE(pending.completion(1));
    pending.hangup("cancel pending hangup");
    pending.stop();
    EXPECT_FALSE(pending.wait());
}

TEST(CallStreamHistory, CompactsLongCallsAndMergesOutOfOrderTerminalIds) {
    call::detail::StreamHistory history;
    for (std::uint32_t stream = 1; stream <= 20000; ++stream)
        history.insert(stream);
    EXPECT_EQ(history.size(), 1u);
    EXPECT_TRUE(history.contains(1));
    EXPECT_TRUE(history.contains(8193));
    EXPECT_TRUE(history.contains(20000));
    EXPECT_FALSE(history.contains(20001));
    history.clear();
    for (auto id : {3u, 1u, 2u, 2u, UINT32_MAX, UINT32_MAX - 1})
        history.insert(id);
    EXPECT_EQ(history.size(), 2u);
    EXPECT_FALSE(history.contains(0));
    EXPECT_FALSE(history.contains(4));
    EXPECT_TRUE(history.contains(UINT32_MAX));
    history.clear();
    for (std::uint32_t id = 1; id <= 30000; ++id)
        history.insert(id * 7);
    EXPECT_LE(history.size(), 8192u);
    EXPECT_TRUE(history.contains(30000 * 7));
    EXPECT_TRUE(history.contains(23000 * 7));
    EXPECT_FALSE(history.contains(30000 * 7 + 1));
}
template <class F> bool eventually(F predicate, std::chrono::milliseconds timeout = 8000ms) {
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
        throw std::runtime_error("future timed out");
    return future.get();
}
std::vector<std::byte> microphone_pcm() {
    std::vector<std::byte> pcm(3200);
    for (std::size_t i = 0; i < pcm.size() / 2; ++i)
        audio_format::put(pcm,
                          i * 2,
                          static_cast<std::uint16_t>(
                              static_cast<std::int16_t>(12000 * std::sin(2 * std::numbers::pi * 440 * i / 16000))),
                          2);
    return pcm;
}
// Pause the Call consumer in an external subscriber, with no Call/audio/mailbox
// mutex held. ReleaseOnExit also releases it on an ASSERT failure.
struct CallConsumerGate {
    std::mutex mutex;
    std::condition_variable changed;
    bool entered{}, released{};
    void enter() {
        std::unique_lock lock(mutex);
        if (entered)
            return;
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
        std::shared_ptr<CallConsumerGate> gate;
        ~ReleaseOnExit() {
            gate->release();
        }
    };
};
TEST(CallAudioFrameCodec, ExactBigEndianRoundTripAndBounds) {
    CallAudioFrame frame;
    frame.flags = 1;
    frame.stream_id = 0x01020304;
    frame.seq = 0x10203040;
    frame.pcm = {std::byte{0x80}, std::byte{0}, std::byte{0xff}, std::byte{0x7f}};
    const auto encoded = CallAudioFrameCodec::encode(frame);
    const std::vector<std::byte> expected{std::byte{1},
                                          std::byte{2},
                                          std::byte{1},
                                          std::byte{1},
                                          std::byte{2},
                                          std::byte{3},
                                          std::byte{4},
                                          std::byte{0x10},
                                          std::byte{0x20},
                                          std::byte{0x30},
                                          std::byte{0x40},
                                          std::byte{0},
                                          std::byte{0},
                                          std::byte{0},
                                          std::byte{4},
                                          std::byte{0x80},
                                          std::byte{0},
                                          std::byte{0xff},
                                          std::byte{0x7f}};
    EXPECT_EQ(encoded, expected);
    EXPECT_EQ(encoded.size(), 15u + frame.pcm.size());
    auto decoded = CallAudioFrameCodec::decode(encoded);
    EXPECT_EQ(decoded.version, 1);
    EXPECT_EQ(decoded.route, 2);
    EXPECT_TRUE(decoded.is_final());
    EXPECT_EQ(decoded.stream_id, frame.stream_id);
    EXPECT_EQ(decoded.seq, frame.seq);
    EXPECT_EQ(decoded.pcm, frame.pcm);
    frame.route = 1;
    frame.stream_id = UINT32_MAX;
    frame.seq = UINT32_MAX;
    frame.pcm.resize(16384);
    decoded = CallAudioFrameCodec::decode(CallAudioFrameCodec::encode(frame));
    EXPECT_EQ(decoded.route, 1);
    EXPECT_EQ(decoded.stream_id, UINT32_MAX);
    EXPECT_EQ(decoded.seq, UINT32_MAX);
    EXPECT_EQ(decoded.pcm.size(), 16384u);
    frame.route = 2;
    frame.stream_id = 0;
    frame.seq = 1;
    frame.flags = 0;
    frame.pcm.resize(2);
    EXPECT_EQ(CallAudioFrameCodec::decode(CallAudioFrameCodec::encode(frame)).stream_id, 0u);
}
TEST(CallAudioFrameCodec, RejectsMalformedHeadersLengthsAndTruncation) {
    CallAudioFrame frame;
    frame.seq = 1;
    frame.pcm.resize(4);
    const auto good = CallAudioFrameCodec::encode(frame);
    for (auto [offset, value] : std::vector<std::pair<std::size_t, unsigned>>{
             {0, 2}, {1, 0}, {1, 3}, {2, 2}, {2, 255}, {10, 0}, {14, 3}, {14, 0}, {11, 1}}) {
        auto bad = good;
        bad[offset] = std::byte(value);
        EXPECT_THROW(CallAudioFrameCodec::decode(bad), std::invalid_argument) << offset;
    }
    for (std::size_t size = 0; size < good.size(); ++size)
        EXPECT_THROW(CallAudioFrameCodec::decode(std::span(good).first(size)), std::invalid_argument) << size;
    auto extra = good;
    extra.push_back(std::byte{});
    EXPECT_THROW(CallAudioFrameCodec::decode(extra), std::invalid_argument);
    frame.pcm.resize(16386);
    EXPECT_THROW(CallAudioFrameCodec::encode(frame), std::invalid_argument);
    frame.pcm.resize(3);
    EXPECT_THROW(CallAudioFrameCodec::encode(frame), std::invalid_argument);
    frame.pcm.clear();
    EXPECT_THROW(CallAudioFrameCodec::encode(frame), std::invalid_argument);
    frame.pcm.resize(2);
    frame.seq = 0;
    EXPECT_THROW(CallAudioFrameCodec::encode(frame), std::invalid_argument);
    frame.seq = 1;
    frame.version = 2;
    EXPECT_THROW(CallAudioFrameCodec::encode(frame), std::invalid_argument);
    frame.version = 1;
    frame.route = 3;
    EXPECT_THROW(CallAudioFrameCodec::encode(frame), std::invalid_argument);
    frame.route = 2;
    frame.flags = 2;
    EXPECT_THROW(CallAudioFrameCodec::encode(frame), std::invalid_argument);
}

struct Socket {
    int fd{-1};
    std::string received;
    explicit Socket(const std::string& path) {
        fd = ::socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
        if (fd < 0)
            throw std::runtime_error("test socket");
        sockaddr_un address{};
        address.sun_family = AF_UNIX;
        if (path.size() >= sizeof(address.sun_path)) {
            ::close(fd);
            fd = -1;
            throw std::runtime_error("test socket path too long");
        }
        std::memcpy(address.sun_path, path.c_str(), path.size() + 1);
        if (::connect(fd, reinterpret_cast<sockaddr*>(&address), sizeof(address)) < 0) {
            ::close(fd);
            fd = -1;
            throw std::runtime_error("test connect failed");
        }
        const auto flags = ::fcntl(fd, F_GETFL, 0);
        ::fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    }
    ~Socket() {
        if (fd >= 0)
            ::close(fd);
    }
    Socket(const Socket&) = delete;
    Socket& operator=(const Socket&) = delete;
    void send(std::string data) {
        std::size_t at{};
        if (!eventually([&] {
                auto n = ::send(fd, data.data() + at, data.size() - at, MSG_NOSIGNAL);
                if (n > 0)
                    at += static_cast<std::size_t>(n);
                else if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)
                    throw std::runtime_error("test socket send");
                return at == data.size();
            }))
            throw std::runtime_error("test send timed out");
    }
    Json response(ModuleManager& manager) {
        if (!eventually([&] {
                manager.tick_all(0.01);
                char bytes[8192];
                auto n = ::recv(fd, bytes, sizeof(bytes), 0);
                if (n > 0)
                    received.append(bytes, static_cast<std::size_t>(n));
                else if (n == 0)
                    throw std::runtime_error("IPC closed before response");
                else if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)
                    throw std::runtime_error("test socket recv");
                return received.find('\n') != std::string::npos;
            }))
            throw std::runtime_error("IPC response timed out");
        const auto end = received.find('\n');
        auto value = Json::parse(received.substr(0, end));
        received.erase(0, end + 1);
        return value;
    }
    Json rpc(ModuleManager& manager, std::string method, Json params = Json::object(), int id = 1) {
        send(Json{{"id", id}, {"method", method}, {"params", std::move(params)}}.dump() + "\n");
        return response(manager);
    }
};
class IpcSwapProvider final : public IModule {
  public:
    explicit IpcSwapProvider(std::string id) : id_(std::move(id)) {
    }
    ModuleManifest manifest() const override {
        ModuleManifest value{id_};
        value.provides_services = {{"test.ipc_provider.v1", 1}};
        return value;
    }
    void init(ModuleContext&) override {
    }
    void start() override {
    }
    void stop() override {
    }
    void shutdown() override {
    }

  private:
    std::string id_;
};

class CallIpc : public ::testing::Test {
  protected:
    std::filesystem::path root;
    std::string url, socket_path;
    pid_t child{-1};
    EventBus bus;
    ServiceRegistry services;
    ModuleManager manager{bus, services, AGENTLUO_TEST_MODULE_DIR, agentluo::validate_contracts_abi};
    std::unique_ptr<runtime::KernelControlProvider> control;
    std::shared_ptr<IAuthService> auth;
    std::shared_ptr<IAudioService> audio;
    std::shared_ptr<IChatService> chat;
    std::shared_ptr<ICallService> call;
    Json health() {
        // 压力夹具返回 8300 条完成记录，显式预算仅适用于本地测试遥测。
        return http::request("GET",
                             url + "/__mock/health",
                             nullptr,
                             {},
                             10000,
                             {},
                             {},
                             {.body_bytes = 8 * 1024 * 1024, .buffered_bytes = 8 * 1024 * 1024})
            .checked();
    }
    void SetUp() override {
        auto pattern = (std::filesystem::temp_directory_path() / "agentluo-callipc-XXXXXX").string();
        auto* made = ::mkdtemp(pattern.data());
        ASSERT_NE(made, nullptr);
        root = made;
        const auto ready = (root / "ready").string();
        socket_path = (root / "control.sock").string();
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
                    call_regression_mock,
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
        control = std::make_unique<runtime::KernelControlProvider>(manager, services);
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
        result(services.find<ISyncService>()->synchronize());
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
        ASSERT_TRUE(manager.load_module(
            {"call", {}, agentluo::encode_module_config({{"timeout_ms", 2000}, {"hangup_timeout_ms", 500}})}))
            << manager.last_error();
        call = services.find<ICallService>();
        ASSERT_TRUE(call);
        ASSERT_TRUE(
            manager.load_module({"local_ipc", {}, agentluo::encode_module_config({{"socket_path", socket_path}})}))
            << manager.last_error();
    }
    void TearDown() override {
        call.reset();
        chat.reset();
        audio.reset();
        auth.reset();
        manager.unload_all();
        control.reset();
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
            root.filename().string().starts_with("agentluo-callipc-"))
            std::filesystem::remove_all(root);
    }
};
TEST_F(CallIpc, EndedIdentityCannotStopRecordingAfterAccountChange) {
    call->start_call();
    ASSERT_TRUE(eventually([&] {
        return call->state() == CallState::Active;
    }));
    call->hangup();
    ASSERT_TRUE(eventually([&] {
        return call->state() == CallState::Ended;
    }));
    audio->start_recording(16000);
    result(auth->login(auth->server_url(), "after-call", "password"));
    std::this_thread::sleep_for(350ms);
    const auto pcm = microphone_pcm();
    audio->inject_input_pcm(pcm, 16000);
    EXPECT_EQ(audio->stop_recording(), pcm);
    EXPECT_EQ(call->state().reason, "user_hangup");
}
TEST_F(CallIpc, InvalidResumeAndRegressiveStatesPreserveActiveCapture) {
    call->start_call();
    ASSERT_TRUE(eventually([&] {
        return call->state() == CallState::Active && health().at("playback_completed") == 1;
    }));
    const auto active = call->state();
    EXPECT_THROW(call->resume_call("wrong-call"), std::invalid_argument);
    http::request("POST", url + "/__regression/call", {{"states", {"preparing", "ringing"}}}).checked();
    ASSERT_TRUE(eventually([&] {
        return call->state().seq == active.seq + 2;
    }));
    EXPECT_EQ(call->state().status, CallState::Active);
    const auto pcm = microphone_pcm();
    audio->inject_input_pcm(pcm, 16000);
    EXPECT_TRUE(eventually([&] {
        return health().at("call_audio_bytes") == pcm.size();
    }));
}
TEST_F(CallIpc, BlockedChatOutboxAndPendingSwitchAllowImmediateHangup) {
    auto hold = [&](bool value) {
        return http::request("POST", url + "/__regression/call", {{"hold_switch", value}})
            .checked()
            .at("waiting")
            .get<int>();
    };
    hold(true);
    http::request("POST", url + "/__mock/control", {{"chat_drop_acks", 1}}).checked();
    auto slow = chat->send_text("blocked", "slow-chat");
    ASSERT_EQ(slow.wait_for(450ms), std::future_status::timeout);
    call->start_call();
    ASSERT_TRUE(eventually(
        [&] {
            return hold(true) == 1;
        },
        600ms));
    call->hangup("cancel-switch");
    ASSERT_TRUE(eventually(
        [&] {
            return call->state() == CallState::Ended;
        },
        500ms));
    EXPECT_EQ(call->state().reason, "cancel-switch");
    EXPECT_EQ(slow.wait_for(0ms), std::future_status::timeout);
    hold(false);
    std::this_thread::sleep_for(200ms);
    EXPECT_EQ(call->state().status, CallState::Ended);
    EXPECT_TRUE(health().at("calls").empty());
}
TEST_F(CallIpc, PendingSwitchDoesNotDelayServiceStop) {
    auto waiting = [&] {
        return http::request("POST", url + "/__regression/call", {{"hold_switch", true}}).checked().at("waiting").get<int>();
    };
    ASSERT_EQ(waiting(), 0);
    call->start_call();
    ASSERT_TRUE(eventually([&] { return waiting() == 1; }));
    const auto start = std::chrono::steady_clock::now();
    ASSERT_TRUE(manager.unload_module("call")) << manager.last_error();
    EXPECT_LT(std::chrono::steady_clock::now() - start, 500ms);
    EXPECT_EQ(call->state().status, CallState::Ended);
    EXPECT_EQ(call->state().reason, "service_stopped");
    http::request("POST", url + "/__regression/call", {{"hold_switch", false}}).checked();
    EXPECT_TRUE(health().at("calls").empty());
}
TEST_F(CallIpc, CancelledAndFailedPlaybackNeverConfirmEvenWithLateCompletion) {
    std::atomic<int> started{}, failures{};
    auto alerts = bus.subscribe<SystemAlertEvent>([&](const auto& event) {
        if (event.message == "call playback failed")
            ++failures;
    });
    // The final packet has been accepted, but the virtual backend has not rendered it yet.
    auto preempt = bus.subscribe<LiveAudioPreemptEvent>([&](const auto& event) {
        if (event.source != "call")
            return;
        const auto stream = ++started;
        if (stream > 2)
            return;
        const auto id = "call:" + std::to_string(stream);
        const auto outcome = stream == 1 ? AudioPlaybackOutcome::Cancelled : AudioPlaybackOutcome::Failed;
        bus.publish(AudioPlaybackStateEvent{id, outcome, {}});
        bus.publish(AudioPlaybackStateEvent{id, AudioPlaybackOutcome::Completed, {}});
    });
    call->start_call();
    ASSERT_TRUE(eventually([&] { return started == 1; }));
    http::request("POST", url + "/__regression/call", {{"streams", 2}}).checked();
    ASSERT_TRUE(eventually([&] { return started == 3 && failures == 1 && health().at("playback_completed") != 0; }));
    const auto received = health().at("calls").at(call->state().call_id).at("completed");
    ASSERT_EQ(received.size(), 1u);
    EXPECT_EQ(received.front().at("stream_id"), 3);
    EXPECT_EQ(call->state().status, CallState::Active);
}
TEST_F(CallIpc, FullDuplexCapturePlaybackBargeInAndHangup) {
    struct Events {
        std::atomic<int> active{}, ended{}, mouth{}, resets{}, completed{};
    };
    auto counters = std::make_shared<Events>();
    auto& active = counters->active;
    auto& ended = counters->ended;
    auto& mouth = counters->mouth;
    auto& resets = counters->resets;
    auto& completed = counters->completed;
    auto s = bus.subscribe<CallStateEvent>([counters](const auto& e) {
        if (e.call.status == CallState::Active)
            ++counters->active;
        if (e.call.status == CallState::Ended)
            ++counters->ended;
    });
    auto l = bus.subscribe<LipSyncFrameEvent>([counters](const auto& e) {
        if (e.rms > 0)
            ++counters->mouth;
        else
            ++counters->resets;
    });
    auto p = bus.subscribe<AudioPlaybackStateEvent>([counters](const auto& e) {
        if (e.outcome == AudioPlaybackOutcome::Completed && e.stream_id == "call:1")
            ++counters->completed;
    });
    EXPECT_EQ(result(call->check_capability("luotianyi")).at("reason").get<std::string>(), "available");
    call->start_call("luotianyi");
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Active && active > 0;
    }));
    const auto id = call->state().call_id;
    ASSERT_FALSE(id.empty());
    const auto pcm = microphone_pcm();
    audio->inject_input_pcm(pcm, 16000);
    ASSERT_TRUE(eventually([&] {
        return health().at("call_audio_bytes") == pcm.size();
    }));
    auto h = health();
    const auto record = h.at("calls").at(id);
    EXPECT_EQ(h.at("call_audio_frames"), 10);
    EXPECT_EQ(record.at("start").at("seq"), 1);
    EXPECT_EQ(record.at("start").at("audio"),
              Json({{"encoding", "pcm_s16le"}, {"sample_rate", 16000}, {"channels", 1}}));
    for (const auto& header : record.at("upload_headers")) {
        EXPECT_EQ(header.at("version"), 1);
        EXPECT_EQ(header.at("route"), 2);
        EXPECT_EQ(header.at("stream_id"), 0);
        EXPECT_EQ(header.at("flags"), 0);
        EXPECT_EQ(header.at("payload_length"), 320);
        EXPECT_LE(header.at("payload_length").get<int>(), 4096);
    }
    ASSERT_TRUE(eventually([&] {
        return mouth > 0 && completed == 1 && health().at("playback_completed") == 1;
    }));
    auto played = audio->captured_playback_bytes();
    EXPECT_EQ(played.size(), 2400u);
    audio->save_captured_playback_wav((root / "call.wav").string());
    auto raw = storage::read(root / "call.wav");
    const auto wav = audio_format::parse(std::as_bytes(std::span(raw.data(), raw.size())));
    EXPECT_EQ(wav.sample_rate, 24000);
    EXPECT_EQ(wav.channels, 1);
    EXPECT_EQ(wav.pcm, played);
    const auto before = audio->flush_count();
    const auto old_resets = resets.load();
    const auto interrupt_at = std::chrono::steady_clock::now();
    http::request("POST", url + "/__mock/trigger_call_interrupt", {{"replay_tombstoned", true}}).checked();
    ASSERT_TRUE(eventually(
        [&] {
            return audio->flush_count() > before && health().at("playback_stopped") == 1;
        },
        1500ms));
    EXPECT_LT(std::chrono::steady_clock::now() - interrupt_at, 1500ms);
    EXPECT_GT(resets.load(), old_resets);
    EXPECT_TRUE(audio->captured_playback_bytes().empty());
    h = health();
    const auto stopped = h.at("calls").at(id).at("stopped").at(0);
    EXPECT_EQ(stopped.at("type").get<std::string>(), "playback.stopped");
    EXPECT_EQ(stopped.at("stop_seq"), 5);
    // 携带已标记墓碑的流的新序号必须被忽略，同时推进游标。
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Active;
    }));
    call->hangup("user_hangup");
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Ended && ended > 0;
    }));
    EXPECT_EQ(call->state().reason, "user_hangup");
    EXPECT_FALSE(health().at("calls").at(id).at("active").get<bool>());
    EXPECT_TRUE(audio->captured_playback_bytes().empty());
    const auto bytes = health().at("call_audio_bytes");
    audio->inject_input_pcm(pcm, 16000);
    EXPECT_EQ(health().at("call_audio_bytes"), bytes);
}
TEST_F(CallIpc, SessionContentionPreservesEveryPatternSampleInOrder) {
    call->start_call();
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Active && health().at("playback_completed") == 1;
    }));
    const auto id = call->state().call_id;
    auto session = services.find<auth_session::State>();
    ASSERT_TRUE(session);
    auto gate = std::make_shared<CallConsumerGate>();
    auto holder = std::async(std::launch::async, [session, gate] {
        std::unique_lock lock(session->mutex);
        gate->enter();
    });
    CallConsumerGate::ReleaseOnExit release{gate};
    ASSERT_TRUE(gate->wait());
    auto injection = std::async(std::launch::async, [audio = audio] {
        std::string expected_hex;
        constexpr char hex[] = "0123456789abcdef";
        for (unsigned block = 0; block < 7; ++block) {
            std::vector<std::byte> pcm(3200 + block * 320);
            for (std::size_t i = 0; i < pcm.size(); ++i) {
                const auto value = (i * 31 + block * 47) & 255;
                pcm[i] = std::byte(value);
                expected_hex += hex[value >> 4];
                expected_hex += hex[value & 15];
            }
            audio->inject_input_pcm(pcm, 16000);
        }
        return expected_hex;
    });
    const auto admitted = injection.wait_for(500ms);
    EXPECT_EQ(health().at("call_audio_bytes"), 0);
    gate->release();
    holder.get();
    const auto expected_hex = injection.get();
    ASSERT_EQ(admitted, std::future_status::ready);
    ASSERT_TRUE(eventually([&] {
        return health().at("call_audio_bytes").get<std::size_t>() == expected_hex.size() / 2;
    }));
    const auto received = http::request("POST", url + "/__regression/call", {{"read_pcm", true}}).checked();
    EXPECT_EQ(received.at(id).get<std::string>(), expected_hex);
    EXPECT_EQ(call->state().status, CallState::Active);
}
TEST_F(CallIpc, QueuedCaptureCannotCrossIdentitySwitchOrLogout) {
    for (const bool logout : {false, true}) {
        SCOPED_TRACE(logout ? "logout" : "account switch");
        call->start_call();
        ASSERT_TRUE(eventually([&] {
            return call->state().status == CallState::Active;
        }));
        const auto before = health().at("call_audio_bytes");
        auto gate = std::make_shared<CallConsumerGate>();
        auto subscription = bus.subscribe<CallStateEvent>([gate](const auto& event) {
            if (event.call.data.value("local_control", "") == "mute")
                gate->enter();
        });
        CallConsumerGate::ReleaseOnExit release{gate};
        bus.publish(CallControlEvent{"mute", false});
        ASSERT_TRUE(gate->wait());
        for (unsigned block = 0; block < 8; ++block) {
            const std::vector<std::byte> pattern(320, std::byte(block * 17));
            audio->inject_input_pcm(pattern, 16000);
        }
        if (logout)
            auth->logout();
        else
            result(auth->login(auth->server_url(), "capture-account-b", "password"));
        // Keep the consumer blocked beyond multiple supervision ticks. Its
        // event stack must hold neither PCM nor control mailbox locks.
        std::this_thread::sleep_for(350ms);
        EXPECT_EQ(health().at("call_audio_bytes"), before);
        gate->release();
        ASSERT_TRUE(eventually([&] {
            return call->state().status == CallState::Ended;
        }));
        EXPECT_EQ(call->state().reason, "authentication_changed");
        audio->inject_input_pcm(microphone_pcm(), 16000);
        EXPECT_EQ(health().at("call_audio_bytes"), before);
    }
}
TEST_F(CallIpc, CaptureMailboxOverflowReportsAndEndsInsteadOfSilentlyDropping) {
    call->start_call();
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Active;
    }));
    auto gate = std::make_shared<CallConsumerGate>();
    auto subscription = bus.subscribe<CallStateEvent>([gate](const auto& event) {
        if (event.call.data.value("local_control", "") == "mute")
            gate->enter();
    });
    std::atomic<int> errors{};
    auto alerts = bus.subscribe<SystemAlertEvent>([&](const auto& event) {
        if (event.message == "call capture/uplink failed")
            ++errors;
    });
    CallConsumerGate::ReleaseOnExit release{gate};
    bus.publish(CallControlEvent{"mute", false});
    ASSERT_TRUE(gate->wait());
    // 160 * 4096 bytes exceeds the capture byte budget. No consumer can
    // drain it while the inline event subscriber is paused.
    const std::vector<std::byte> pcm(4096, std::byte{0x5a});
    for (int i = 0; i < 160; ++i)
        audio->inject_input_pcm(pcm, 16000);
    gate->release();
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Ended;
    }));
    EXPECT_EQ(call->state().reason, "uplink_error");
    EXPECT_GT(errors.load(), 0);
    EXPECT_EQ(health().at("call_audio_bytes"), 0);
}
TEST_F(CallIpc, ResumeKeepsCallIdentityAndCursor) {
    call->start_call("luotianyi");
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Active && health().at("playback_completed") == 1;
    }));
    const auto id = call->state().call_id;
    // 丢失一个未确认的上行帧；恢复时必须重放其原始 seq 和字节。
    http::request("POST", url + "/__mock/control", {{"call_drop_audio_frames", 1}}).checked();
    const auto pcm = microphone_pcm();
    audio->inject_input_pcm(std::span(pcm).first(320), 16000);
    ASSERT_TRUE(eventually([&] {
        return health().at("calls").at(id).at("dropped_audio_frames") == 1;
    }));
    call->resume_call();
    ASSERT_TRUE(eventually([&] {
        return health().at("calls").at(id).at("resumes") == 1 && call->state().status == CallState::Active;
    }));
    EXPECT_EQ(call->state().call_id, id);
    EXPECT_EQ(call->state().data.at("type").get<std::string>(), "call.resumed");
    EXPECT_EQ(call->state().data.at("last_contiguous_server_seq"), 4);
    ASSERT_TRUE(eventually([&] {
        return health().at("call_audio_frames") == 1;
    }));
    audio->inject_input_pcm(pcm, 16000);
    ASSERT_TRUE(eventually([&] {
        return health().at("call_audio_frames") == 11;
    }));
    EXPECT_EQ(health().at("call_audio_bytes"), 3520);
    call->hangup();
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Ended;
    }));
    EXPECT_EQ(call->state().reason, "user_hangup");
}
TEST_F(CallIpc, DisconnectAutomaticallyResumesAndReplaysUnacknowledgedAudio) {
    call->start_call();
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Active && health().at("playback_completed") == 1;
    }));
    const auto id = call->state().call_id;
    http::request("POST", url + "/__mock/control", {{"call_drop_audio_frames", 1}}).checked();
    const auto pcm = microphone_pcm();
    audio->inject_input_pcm(std::span(pcm).first(320), 16000);
    ASSERT_TRUE(eventually([&] {
        return health().at("calls").at(id).at("dropped_audio_frames") == 1;
    }));
    http::request("POST", url + "/__regression/call", {{"disconnect", true}}).checked();
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Active && health().at("calls").at(id).at("resumes") == 1;
    }));
    EXPECT_EQ(call->state().call_id, id);
    EXPECT_EQ(call->state().data.at("last_contiguous_server_seq"), 4);
    ASSERT_TRUE(eventually([&] {
        return health().at("call_audio_frames") == 1;
    }));
    EXPECT_EQ(health().at("playback_completed"), 1);
    audio->inject_input_pcm(std::span(pcm).first(320), 16000);
    ASSERT_TRUE(eventually([&] {
        return health().at("call_audio_frames") == 2;
    }));
}
TEST_F(CallIpc, ResumeReplaysMoreThanSocketBudgetBeforeNewCaptureAndControl) {
    call->start_call();
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Active && health().at("playback_completed") == 1;
    }));
    const auto id = call->state().call_id;
    constexpr int frame_count = 300;
    http::request("POST", url + "/__mock/control", {{"call_drop_audio_frames", frame_count}}).checked();
    const std::vector<std::byte> pcm(256);
    for (int frame = 0; frame < frame_count; ++frame)
        audio->inject_input_pcm(pcm, 16000);
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Ended ||
               health().at("calls").at(id).at("dropped_audio_frames") == frame_count;
    }));
    ASSERT_EQ(call->state().status, CallState::Active);
    call->resume_call();
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Active && health().at("calls").at(id).at("resumes") == 1 &&
               health().at("call_audio_bytes") == pcm.size() * frame_count;
    }));
    audio->inject_input_pcm(pcm, 16000);
    ASSERT_TRUE(eventually([&] {
        return health().at("call_audio_bytes") == pcm.size() * (frame_count + 1);
    }));
    call->hangup();
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Ended;
    }));
    EXPECT_EQ(call->state().reason, "user_hangup");
    EXPECT_EQ(health().at("calls").at(id).at("hangups").size(), 1u);
}
TEST_F(CallIpc, RecoveryExhaustionEndsCallAndStopsCapture) {
    call->start_call();
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Active;
    }));
    ASSERT_EQ(::kill(child, SIGTERM), 0);
    int status{};
    ASSERT_EQ(::waitpid(child, &status, 0), child);
    child = -1;
    ASSERT_TRUE(eventually(
        [&] {
            return call->state().status == CallState::Ended;
        },
        15000ms));
    EXPECT_EQ(call->state().reason, "recovery_timeout");
    const auto before = audio->flush_count();
    audio->inject_input_pcm(microphone_pcm(), 16000);
    EXPECT_EQ(audio->flush_count(), before);
    EXPECT_TRUE(audio->captured_playback_bytes().empty());
}
TEST_F(CallIpc, PlaybackRenderedDuringDisconnectIsConfirmedOnceAfterResume) {
    call->start_call();
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Active && health().at("playback_completed") == 1;
    }));
    std::atomic<bool> rendered{};
    auto completion = bus.subscribe<AudioPlaybackStateEvent>([&](const auto& event) {
        if (event.outcome == AudioPlaybackOutcome::Completed && event.stream_id == "call:2")
            rendered = true;
    });
    const auto cursor = call->state().seq;
    http::request("POST", url + "/__regression/call", {{"streams", 1}, {"pcm_bytes", 12000}, {"resume_delay", 0.8}})
        .checked();
    ASSERT_TRUE(eventually([&] {
        return call->state().seq == cursor + 2;
    }));
    http::request("POST", url + "/__regression/call", {{"disconnect", true}}).checked();
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Reconnecting;
    }));
    ASSERT_TRUE(eventually([&] {
        return rendered.load();
    }));
    EXPECT_EQ(health().at("playback_completed"), 1);
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Active && health().at("playback_completed") == 2;
    }));
    const auto id = call->state().call_id;
    EXPECT_EQ(health().at("calls").at(id).at("completed").at(1).at("stream_id"), 2);
}
TEST_F(CallIpc, CompletedStreamsDoNotExhaustActiveLimitAndCannotReplayOrReuse) {
    call->start_call();
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Active && health().at("playback_completed") == 1;
    }));
    for (int completed = 1; completed < 8300;) {
        const int count = std::min(128, 8300 - completed);
        http::request("POST", url + "/__regression/call", {{"streams", count}}).checked();
        completed += count;
        ASSERT_TRUE(eventually([&] {
            return call->state().status == CallState::Ended || health().at("playback_completed") == completed;
        }));
        ASSERT_EQ(call->state().status, CallState::Active) << call->state().reason;
    }
    const auto played = audio->captured_playback_bytes().size();
    const auto cursor = call->state().seq;
    http::request("POST", url + "/__regression/call", {{"stale_audio", true}}).checked();
    ASSERT_TRUE(eventually([&] {
        return call->state().seq > cursor;
    }));
    EXPECT_EQ(audio->captured_playback_bytes().size(), played);
    EXPECT_EQ(health().at("playback_completed"), 8300);
    http::request("POST", url + "/__regression/call", {{"reuse_stream", true}}).checked();
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Ended;
    }));
    EXPECT_EQ(call->state().reason, "protocol_error");
}
TEST_F(CallIpc, SaturatedControlsAndDuplicateCompletionsDoNotBlockHangupOrCapability) {
    call->start_call();
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Active && health().at("playback_completed") == 1;
    }));
    auto gate = std::make_shared<CallConsumerGate>();
    auto subscription = bus.subscribe<CallStateEvent>([gate](const auto& event) {
        if (event.call.data.value("local_control", "") == "mute")
            gate->enter();
    });
    CallConsumerGate::ReleaseOnExit release{gate};
    bus.publish(CallControlEvent{"mute", true});
    ASSERT_TRUE(gate->wait());
    // These synchronous publishers must return while the Call consumer is
    // paused; they cannot wait for queue space or call back into audio controls.
    for (int i = 0; i < 2000; ++i) {
        bus.publish(CallControlEvent{"mute", static_cast<bool>(i % 2)});
        bus.publish(AudioPlaybackStateEvent{"call:1", AudioPlaybackOutcome::Completed, {}});
        bus.publish(AudioPlaybackStateEvent{"call:not-a-number", AudioPlaybackOutcome::Completed, {}});
    }
    EXPECT_THROW(call->start_call("luotianyi"), std::runtime_error);
    EXPECT_THROW(call->resume_call(call->state().call_id), std::runtime_error);
    Socket client(socket_path);
    const auto rejected = client.rpc(manager, "call.start", {{"character_id", "luotianyi"}});
    EXPECT_FALSE(rejected.at("ok").get<bool>());
    call->hangup("user_hangup");
    EXPECT_EQ(result(call->check_capability("luotianyi")).at("reason"), "available");
    // The timer runs several times while all ordinary control slots are full.
    // Before the mailbox fix, this throws out of the timer thread and terminates.
    std::this_thread::sleep_for(350ms);
    gate->release();
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Ended;
    }));
    EXPECT_EQ(call->state().reason, "user_hangup");
    const auto record = health().at("calls").at(call->state().call_id);
    EXPECT_EQ(record.at("hangups").size(), 1u);
    EXPECT_EQ(record.at("completed").size(), 1u);
}
TEST_F(CallIpc, NetworkMailboxBackpressureClosesThenResumesSameCallFromCursor) {
    call->start_call();
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Active && health().at("playback_completed") == 1;
    }));
    const auto id = call->state().call_id;
    const auto cursor = call->state().seq;
    auto gate = std::make_shared<CallConsumerGate>();
    auto subscription = bus.subscribe<CallStateEvent>([gate](const auto& event) {
        if (event.call.data.value("local_control", "") == "mute")
            gate->enter();
    });
    CallConsumerGate::ReleaseOnExit release{gate};
    bus.publish(CallControlEvent{"mute", true});
    ASSERT_TRUE(gate->wait());
    http::request("POST", url + "/__regression/call", {{"flood_acks", 2048}}).checked();
    // The consumer is still paused, so only bounded ingress can close this
    // socket. The next generation cannot start until the gate is released.
    ASSERT_TRUE(eventually([&] {
        return !http::request("POST", url + "/__regression/call", Json::object()).checked().at("connected").get<bool>();
    }));
    gate->release();
    ASSERT_TRUE(eventually([&] {
        const auto snapshot = health();
        return call->state().status == CallState::Active && snapshot.at("calls").at(id).at("resumes") == 1 &&
               snapshot.at("playback_completed") == 2;
    }));
    EXPECT_EQ(call->state().call_id, id);
    EXPECT_EQ(call->state().seq, cursor + 2);
    EXPECT_EQ(call->state().data.at("last_contiguous_server_seq"), cursor);
    const auto completed = health().at("calls").at(id).at("completed");
    ASSERT_EQ(completed.size(), 2u);
    EXPECT_EQ(completed.at(0).at("stream_id"), 1);
    EXPECT_EQ(completed.at(1).at("stream_id"), 2);
    bus.publish(CallControlEvent{"mute", false});
    ASSERT_TRUE(eventually([&] {
        return !call->state().data.value("muted", true);
    }));
    const auto pcm = microphone_pcm();
    audio->inject_input_pcm(std::span(pcm).first(320), 16000);
    ASSERT_TRUE(eventually([&] {
        return health().at("call_audio_frames") == 1;
    }));
}
TEST_F(CallIpc, OversizedDeclaredTransportFrameResumesWithoutWaitingForPayload) {
    call->start_call();
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Active && health().at("playback_completed") == 1;
    }));
    const auto id = call->state().call_id;
    const auto cursor = call->state().seq;
    http::request("POST", url + "/__regression/call", {{"oversized_header", true}}).checked();
    ASSERT_TRUE(eventually(
        [&] {
            return call->state().status == CallState::Active && health().at("calls").at(id).at("resumes") == 1;
        },
        12000ms));
    EXPECT_EQ(call->state().call_id, id);
    EXPECT_EQ(call->state().seq, cursor);
    EXPECT_EQ(health().at("playback_completed"), 1);
}
TEST_F(CallIpc, StoppedServiceRejectsStartResumeAndCapability) {
    call->start_call();
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Active;
    }));
    auto gate = std::make_shared<CallConsumerGate>();
    auto subscription = bus.subscribe<CallStateEvent>([gate](const auto& event) {
        if (event.call.data.value("local_control", "") == "mute")
            gate->enter();
    });
    CallConsumerGate::ReleaseOnExit release{gate};
    bus.publish(CallControlEvent{"mute", true});
    ASSERT_TRUE(gate->wait());
    for (std::size_t i = 0; i < call::detail::Mailbox::kControlCount; ++i)
        bus.publish(CallControlEvent{"mute", static_cast<bool>(i % 2)});
    auto retained = call;
    call.reset();
    auto releaser = std::async(std::launch::async, [retained, gate] {
        CallConsumerGate::ReleaseOnExit release_gate{gate};
        return eventually([&] {
            try {
                result(retained->check_capability("luotianyi"));
                return false;
            } catch (const std::runtime_error&) {
                return true;
            }
        });
    });
    ASSERT_TRUE(manager.unload_module("call")) << manager.last_error();
    EXPECT_TRUE(releaser.get());
    EXPECT_THROW(retained->start_call("luotianyi"), std::runtime_error);
    EXPECT_THROW(retained->resume_call("previous-call"), std::runtime_error);
    EXPECT_THROW(retained->check_capability("luotianyi"), std::runtime_error);
}
TEST_F(CallIpc, SparseCompletedStreamIdsDoNotExhaustHistoryWindow) {
    call->start_call();
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Active && health().at("playback_completed") == 1;
    }));
    for (int completed = 1; completed < 8300;) {
        const int count = std::min(128, 8300 - completed);
        http::request("POST", url + "/__regression/call", {{"streams", count}, {"stream_step", 7}}).checked();
        completed += count;
        ASSERT_TRUE(eventually([&] {
            return call->state().status == CallState::Ended || health().at("playback_completed") == completed;
        }));
        ASSERT_EQ(call->state().status, CallState::Active) << call->state().reason;
    }
    const auto cursor = call->state().seq;
    const auto played = audio->captured_playback_bytes().size();
    http::request("POST", url + "/__regression/call", {{"stale_audio", true}, {"stale_id", 1 + 8299 * 7}}).checked();
    ASSERT_TRUE(eventually([&] {
        return call->state().seq > cursor;
    }));
    EXPECT_EQ(audio->captured_playback_bytes().size(), played);
    EXPECT_EQ(health().at("playback_completed"), 8300);
}
TEST_F(CallIpc, EarlyStopTombstoneStillSuppressesReorderedStreamStart) {
    call->start_call();
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Active && health().at("playback_completed") == 1;
    }));
    const auto cursor = call->state().seq;
    http::request("POST", url + "/__regression/call", {{"stop_before_start", true}}).checked();
    ASSERT_TRUE(eventually([&] {
        return call->state().seq == cursor + 3 || call->state().status == CallState::Ended;
    }));
    EXPECT_EQ(call->state().status, CallState::Active);
    ASSERT_TRUE(eventually([&] {
        return health().at("playback_stopped") == 1;
    }));
    EXPECT_EQ(health().at("playback_completed"), 1);
    EXPECT_TRUE(audio->captured_playback_bytes().empty());
}
TEST_F(CallIpc, LocalUiMuteGatesUplinkAndBargeInFlushesWithoutEndingCall) {
    call->start_call("luotianyi");
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Active;
    }));
    bus.publish(CallControlEvent{"mute", true});
    ASSERT_TRUE(eventually([&] {
        return call->state().data.value("muted", false);
    }));
    const auto before = health().at("call_audio_bytes");
    audio->inject_input_pcm(microphone_pcm(), 16000);
    EXPECT_EQ(health().at("call_audio_bytes"), before);
    bus.publish(CallControlEvent{"mute", false});
    ASSERT_TRUE(eventually([&] {
        return !call->state().data.value("muted", true);
    }));
    const auto pcm = microphone_pcm();
    audio->inject_input_pcm(pcm, 16000);
    ASSERT_TRUE(eventually([&] {
        return health().at("call_audio_bytes").get<std::uint64_t>() == before.get<std::uint64_t>() + pcm.size();
    }));
    const auto flushed = audio->flush_count();
    bus.publish(CallControlEvent{"barge_in", false});
    ASSERT_TRUE(eventually([&] {
        return audio->flush_count() > flushed && call->state().data.value("local_control", "") == "barge_in";
    }));
    EXPECT_EQ(call->state().status, CallState::Active);
    bus.publish(CallControlEvent{"mute", true});
    ASSERT_TRUE(eventually([&] {
        return call->state().data.value("muted", false);
    }));
    call->hangup();
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Ended;
    }));
    call->start_call("luotianyi");
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Active;
    }));
    EXPECT_FALSE(call->state().data.value("muted", true));
}
TEST_F(CallIpc, InterruptRetiresMissingAudioWithoutWaitingForReplay) {
    http::request("POST", url + "/__mock/control", {{"call_hold_audio", true}}).checked();
    call->start_call("luotianyi");
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Active;
    }));
    const auto id = call->state().call_id;
    const auto before = audio->flush_count();
    ASSERT_TRUE(eventually([&] {
        return health().at("calls").at(id).at("seq") == 4;
    }));
    http::request("POST", url + "/__mock/trigger_call_interrupt").checked();
    ASSERT_TRUE(eventually(
        [&] {
            return health().at("playback_stopped") == 1 && audio->flush_count() > before;
        },
        1500ms));
    EXPECT_TRUE(audio->captured_playback_bytes().empty());
    EXPECT_EQ(health().at("playback_completed"), 0);
    call->hangup();
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Ended;
    }));
    EXPECT_EQ(call->state().reason, "user_hangup");
    EXPECT_EQ(health().at("calls").at(id).at("seq"), 6);
}
TEST_F(CallIpc, HangupTimeoutClosesSocketAndStopsCapture) {
    http::request("POST", url + "/__mock/control", {{"call_drop_ended", true}}).checked();
    call->start_call("luotianyi");
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Active;
    }));
    call->hangup();
    ASSERT_TRUE(eventually(
        [&] {
            return call->state().status == CallState::Ended;
        },
        2000ms));
    EXPECT_EQ(call->state().reason, "hangup_timeout");
    EXPECT_TRUE(audio->captured_playback_bytes().empty());
    ASSERT_TRUE(eventually([&] {
        return health().at("active_calls") == 0;
    }));
    audio->inject_input_pcm(microphone_pcm(), 16000);
    EXPECT_EQ(health().at("call_audio_frames"), 0);
}
TEST_F(CallIpc, MissingControlKeepsChatCallAndEventsAvailable) {
    control->shutdown();
    Socket socket(socket_path);
    EXPECT_EQ(socket.rpc(manager, "module.list")["error"]["code"], "MODULE_OPERATION_FAILED");
    EXPECT_TRUE(socket.rpc(manager, "chat.send_text", {{"text", "without control"}}).at("ok").get<bool>());
    EXPECT_TRUE(socket.rpc(manager, "chat.send_touch", {{"touch_area", "head"}}).at("ok").get<bool>());
    EXPECT_TRUE(
        socket.rpc(manager, "sensor.event", {{"kind", "touch"}, {"payload", Json::object()}}).at("ok").get<bool>());
    EXPECT_TRUE(socket.rpc(manager, "call.start", {{"character_id", "luotianyi"}}).at("ok").get<bool>());
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Active;
    }));
    EXPECT_TRUE(socket.rpc(manager, "call.hangup").at("ok").get<bool>());
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Ended;
    }));
}

TEST_F(CallIpc, UnixRpcSensorsMissingServicesAndRuntimeHotPlug) {
    EXPECT_TRUE(services.find<ILocalIpcService>());
    Socket first(socket_path), second(socket_path);
    struct stat st{};
    ASSERT_EQ(::stat(socket_path.c_str(), &st), 0);
    EXPECT_EQ(st.st_mode & 0777, 0600);
    // module.list 原样返回模块 ID 依赖；通话所需的服务由 manifest 单独声明。
    const auto modules = manager.list_modules();
    const auto call_info = std::find_if(modules.begin(), modules.end(), [](const auto& info) {
        return info.manifest.id == "call";
    });
    ASSERT_NE(call_info, modules.end());
    const Json expected_dependencies =
        Json::array({{{"service_id", IAuthService::kServiceId}, {"min_version", 1}, {"required", true}},
                     {{"service_id", IAudioService::kServiceId}, {"min_version", 1}, {"required", true}},
                     {{"service_id", IChatService::kServiceId}, {"min_version", 1}, {"required", false}}});
    EXPECT_EQ(Json(call_info->manifest.service_dependencies), expected_dependencies);
    auto listed = first.rpc(manager, "module.list");
    ASSERT_TRUE(listed.at("ok"));
    bool found = false;
    for (const auto& info : listed.at("result").at("modules"))
        if (info.at("id") == "call") {
            found = true;
            EXPECT_EQ(info.at("state").get<std::string>(), "started");
            EXPECT_EQ(info.at("requires"), Json::array());
            EXPECT_EQ(info.at("optional"), Json::array());
        }
    EXPECT_TRUE(found);
    struct Events {
        std::atomic<int> sensors{}, expressions{}, touches{};
        Json sensor;
        std::mutex mutex;
    };
    auto counters = std::make_shared<Events>();
    auto& sensors = counters->sensors;
    auto& expressions = counters->expressions;
    auto& touches = counters->touches;
    auto& sensor = counters->sensor;
    auto& sensor_mutex = counters->mutex;
    auto sub = bus.subscribe<SensorEvent>([counters](const auto& e) {
        std::lock_guard lock(counters->mutex);
        counters->sensor = {{"kind", e.kind}, {"payload", e.payload}};
        ++counters->sensors;
    });
    auto exp = bus.subscribe<ExpressionEvent>([counters](const auto& e) {
        if (e.expression == "smile")
            ++counters->expressions;
    });
    auto touch = bus.subscribe<ServerAckEvent>([counters](const auto& e) {
        if (e.receipt.value("received_event_type", std::string{}) == "user_touch")
            ++counters->touches;
    });
    // NDJSON 允许部分写入，以及一次读取包含多个请求。
    first.send("{\"id\":11,\"method\":\"sensor.event\",");
    auto other = second.rpc(manager, "module.list", Json::object(), 20);
    EXPECT_EQ(other.at("id"), 20);
    EXPECT_TRUE(other.at("ok"));
    first.send("\"params\":{\"kind\":\"temperature\",\"payload\":{\"celsius\":23.5}}}\n{\"id\":12,\"method\":\"live2d."
               "set_expression\",\"params\":{\"expression\":\"smile\"}}\n");
    auto received = first.response(manager);
    EXPECT_TRUE(received.at("ok"));
    EXPECT_EQ(received.at("id"), 11);
    EXPECT_TRUE(first.response(manager).at("ok"));
    EXPECT_EQ(sensors, 1);
    EXPECT_EQ(expressions, 1);
    {
        std::lock_guard lock(sensor_mutex);
        EXPECT_EQ(sensor.at("kind").get<std::string>(), "temperature");
        EXPECT_DOUBLE_EQ(sensor.at("payload").at("celsius").get<double>(), 23.5);
    }
    EXPECT_TRUE(first.rpc(manager, "chat.send_text", {{"text", "IPC text"}}).at("ok"));
    EXPECT_TRUE(second.rpc(manager, "chat.send_touch", {{"touch_area", "head"}}).at("ok"));
    ASSERT_TRUE(eventually([&] {
        return touches > 0;
    }));
    EXPECT_EQ(first.rpc(manager, "dynamics.create", {{"content", "hello"}}).at("error").at("code").get<std::string>(),
              "MODULE_NOT_LOADED");
    EXPECT_EQ(first.rpc(manager, "module.unload", {{"id", "local_ipc"}}).at("error").at("code").get<std::string>(),
              "SELF_UNLOAD_FORBIDDEN");
    auto required_auth = first.rpc(manager, "module.unload", {{"id", "auth"}});
    EXPECT_EQ(required_auth["error"]["code"], "MODULE_OPERATION_FAILED");
    EXPECT_EQ(required_auth["error"]["message"], "module has required consumers");
    // 释放测试句柄，使卸载也能释放 DSO。
    call.reset();
    auto unloaded = first.rpc(manager, "module.unload", {{"id", "call"}});
    ASSERT_TRUE(unloaded.at("ok")) << unloaded.dump();
    EXPECT_FALSE(services.find<ICallService>());
    auto missing = second.rpc(manager, "call.start", {{"character_id", "luotianyi"}});
    ASSERT_FALSE(missing.at("ok").get<bool>());
    EXPECT_EQ(missing.at("error").at("code").get<std::string>(), "MODULE_NOT_LOADED");
    auto loaded = first.rpc(manager,
                            "module.load",
                            {{"id", "call"},
                             {"path", (std::filesystem::path(AGENTLUO_TEST_MODULE_DIR) / "libmod_call.so").string()},
                             {"config", {{"timeout_ms", 2000}}}});
    ASSERT_TRUE(loaded.at("ok")) << loaded.dump();
    call = services.find<ICallService>();
    ASSERT_TRUE(call);
    EXPECT_EQ(result(call->check_capability("luotianyi")).at("reason").get<std::string>(), "available");
    EXPECT_TRUE(first.rpc(manager, "call.start", {{"character_id", "luotianyi"}}).at("ok"));
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Active;
    }));
    EXPECT_TRUE(second.rpc(manager, "call.hangup", {{"reason", "user_hangup"}}).at("ok"));
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Ended;
    }));
    EXPECT_FALSE(first.rpc(manager, "module.unload", {{"id", "audio"}}).at("ok").get<bool>());
    chat.reset();
    ASSERT_TRUE(first.rpc(manager, "module.unload", {{"id", "chat_ws"}}).at("ok"));
    EXPECT_EQ(
        second.rpc(manager, "chat.send_text", {{"text", "unavailable"}}).at("error").at("code").get<std::string>(),
        "MODULE_NOT_LOADED");
    EXPECT_TRUE(first.rpc(manager, "call.start", {{"character_id", "luotianyi"}}).at("ok"));
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Active;
    }));
    EXPECT_TRUE(first.rpc(manager, "call.hangup").at("ok"));
    ASSERT_TRUE(eventually([&] {
        return call->state().status == CallState::Ended;
    }));
    call.reset();
    const auto reloaded = first.rpc(manager, "module.reload", {{"id", "call"}});
    ASSERT_TRUE(reloaded.at("ok").get<bool>()) << reloaded.dump();
    EXPECT_EQ(reloaded.at("result"), Json({{"id", "call"}}));
    call = services.find<ICallService>();
    ASSERT_TRUE(call);
    // Factories keep the swap regression independent of optional graphics/audio backends.
    manager.register_factory("ipc_provider_a", [] {
        return new IpcSwapProvider("ipc_provider_a");
    });
    manager.register_factory("ipc_provider_b", [] {
        return new IpcSwapProvider("ipc_provider_b");
    });
    ASSERT_TRUE(first.rpc(manager, "module.load", {{"id", "ipc_provider_a"}}).at("ok").get<bool>());
    const auto swapped =
        first.rpc(manager, "module.swap", {{"old_id", "ipc_provider_a"}, {"new_id", "ipc_provider_b"}});
    ASSERT_TRUE(swapped.at("ok").get<bool>()) << swapped.dump();
    EXPECT_EQ(swapped.at("result"), Json({{"old_id", "ipc_provider_a"}, {"new_id", "ipc_provider_b"}}));
    ASSERT_TRUE(first.rpc(manager, "module.unload", {{"id", "ipc_provider_b"}}).at("ok").get<bool>());
    const auto audit = control->audit();
    ASSERT_FALSE(audit.empty());
    bool required_consumer = false;
    for (const auto& entry : audit) {
        EXPECT_EQ(entry.subject, "local_ipc");
        required_consumer |= entry.module == "auth" && entry.code == KernelControlCode::DependencyRequired;
    }
    EXPECT_TRUE(required_consumer);
    first.send("not-json\n");
    EXPECT_EQ(first.response(manager).at("error").at("code").get<std::string>(), "PARSE_ERROR");
    first.send("{\"id\":31,\"method\":\"module.list\"}\n{\"id\":32,\"method\":\"unknown\"}\n");
    auto ordered = first.response(manager);
    EXPECT_EQ(ordered.at("id"), 31);
    EXPECT_TRUE(ordered.at("ok"));
    ordered = first.response(manager);
    EXPECT_EQ(ordered.at("id"), 32);
    EXPECT_EQ(ordered.at("error").at("code").get<std::string>(), "METHOD_NOT_FOUND");
    ASSERT_TRUE(manager.unload_module("local_ipc"));
    EXPECT_FALSE(std::filesystem::exists(socket_path));
}
}
