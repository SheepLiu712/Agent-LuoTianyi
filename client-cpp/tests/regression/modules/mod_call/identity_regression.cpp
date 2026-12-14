// Real WebSocket + deterministic audio/event barriers; Linux native only.
#include "auth/test_auth.hpp"
#include "call_service.hpp"
#include "wire.hpp"
#include <agentluo/contracts/audio.hpp>
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/call.hpp>
#include <agentluo/contracts/call_audio_frame.hpp>
#include <agentluo/contracts/json.hpp>
#include <agentluo/contracts/system.hpp>
#include <agentluo/kernel/module.hpp>
#include <agentluo/support/async_service.hpp>
#include <agentluo/support/audio_format.hpp>
#include <agentluo/support/auth/session.hpp>
#include <cstddef>
#include <functional>
#include <future>
#include <ixwebsocket/IXConnectionState.h>
#include <ixwebsocket/IXNetSystem.h>
#include <ixwebsocket/IXWebSocketServer.h>
#include <map>
#include <span>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#include "regression_check.hpp"
#include <iostream>

using namespace agentluo;
using namespace agentluo::call::detail;
using namespace std::chrono_literals;

namespace {
class IdentityAudio final : public IAudioService {
    mutable std::mutex mutex_;
    std::function<void(std::span<const std::byte>)> callback_;

  public:
    std::atomic<int> stops{}, flushes{};
    void play_pcm(std::span<const std::byte>, int, int) override {
    }
    void set_volume(float) override {
    }
    bool try_start_capture(const std::string&, int, int, AudioCaptureCallback fn, AudioCaptureErrorCallback) override {
        std::lock_guard lock(mutex_);
        callback_ = std::move(fn);
        return true;
    }
    void stop_capture_for_owner(const std::string&) override {
        // As in virtual/ALSA backends, stop is a callback quiescence barrier.
        std::lock_guard lock(mutex_);
        callback_ = {};
        ++stops;
    }
    bool capturing() const {
        std::lock_guard lock(mutex_);
        return bool(callback_);
    }
    auto saved_callback() const {
        std::lock_guard lock(mutex_);
        return callback_;
    }
    void inject_input_pcm(std::span<const std::byte> pcm, int) override {
        std::lock_guard lock(mutex_);
        if (callback_)
            callback_(pcm);
    }
    std::string backend() const override {
        return "identity-test";
    }
    void set_backend(std::string) override {
    }
    void flush_playback() override {
        ++flushes;
    }
    void cancel_playback_stream(const std::string&) override {
        ++flushes;
    }
    void play_pcm_stream_chunk(std::string, std::span<const std::byte>, int, int, bool) override {
    }
    void play_wav_bytes(std::span<const std::byte>) override {
    }
    void start_recording(int) override {
    }
    std::vector<std::byte> stop_recording() override {
        return {};
    }
    void inject_input_wav(std::string) override {
    }
    std::vector<std::byte> captured_playback_bytes() const override {
        return {};
    }
    void save_captured_playback_wav(std::string) const override {
    }
    std::size_t flush_count() const override {
        return flushes;
    }
};

template <class Predicate> void await(Predicate predicate) {
    const auto deadline = Clock::now() + 5s;
    while (!predicate()) {
        REGRESSION_CHECK(Clock::now() < deadline);
        std::this_thread::sleep_for(2ms);
    }
}
struct Gate {
    std::mutex mutex;
    std::condition_variable changed;
    bool armed{}, entered{}, released{};
    void arm() {
        std::lock_guard lock(mutex);
        armed = true;
        entered = released = false;
    }
    void pause() {
        std::unique_lock lock(mutex);
        if (!armed)
            return;
        armed = false;
        entered = true;
        changed.notify_all();
        REGRESSION_CHECK(changed.wait_for(lock, 5s, [&] {
            return released;
        }));
    }
    void wait() {
        std::unique_lock lock(mutex);
        REGRESSION_CHECK(changed.wait_for(lock, 5s, [&] {
            return entered;
        }));
    }
    void release() {
        {
            std::lock_guard lock(mutex);
            released = true;
        }
        changed.notify_all();
    }
};
} // namespace

int main() {
    ix::initNetSystem();
    EventBus events;
    ServiceRegistry services;
    auto session = std::make_shared<auth_session::State>();
    auto audio = std::make_shared<IdentityAudio>();
    ix::WebSocketServer server(0, "127.0.0.1");
    server.disablePerMessageDeflate();
    Gate handshake, consumer, preparing;
    std::atomic<int> opens{}, authentications{}, starts{}, resumes{}, uploads{}, binary_received{};
    std::atomic<bool> drop_next{};
    std::mutex received_mutex;
    std::vector<std::byte> received_pcm;
    server.setOnClientMessageCallback([&](auto, ix::WebSocket& socket, const auto& message) {
        if (message->type == ix::WebSocketMessageType::Open) {
            ++opens;
            handshake.pause();
            socket.sendText(Json{{"type", "system_ready"}}.dump());
            return;
        }
        if (message->type != ix::WebSocketMessageType::Message)
            return;
        if (message->binary) {
            ++binary_received;
            if (drop_next.exchange(false)) {
                return;
            }
            ++uploads;
            const auto frame =
                CallAudioFrameCodec::decode(std::as_bytes(std::span(message->str.data(), message->str.size())));
            {
                std::lock_guard lock(received_mutex);
                received_pcm.insert(received_pcm.end(), frame.pcm.begin(), frame.pcm.end());
            }
            socket.sendText(
                Json{{"protocol", "call.v1"}, {"type", "ack"}, {"call_id", "identity-call"}, {"ack_seq", frame.seq}}
                    .dump());
            return;
        }
        const auto value = Json::parse(message->str);
        const auto type = value.value("type", "");
        if (type == "user_auth") {
            ++authentications;
            socket.sendText(Json{{"type", "auth_ok"}}.dump());
        } else if (type == "call.start") {
            ++starts;
            socket.sendText(
                Json{{"protocol", "call.v1"}, {"type", "call.active"}, {"call_id", "identity-call"}, {"seq", 1}}
                    .dump());
        } else if (type == "call.resume") {
            ++resumes;
        }
    });
    REGRESSION_CHECK(server.listenAndStart());
    auto auth =
        std::make_shared<auth_session::TestAuth>("http://127.0.0.1:" + std::to_string(server.getPort()), session);
    services.register_service<auth_session::State>(session);
    services.register_service<IAuthService>(auth);
    services.register_service<IAudioService>(audio);
    auto call = std::make_shared<CallService>(services, events, Json{{"timeout_ms", 2000}});
    auto subscription = events.subscribe<CallStateEvent>([&](const auto& event) {
        if (event.call.data.value("local_control", "") == "mute")
            consumer.pause();
        if (event.call.status == CallState::Preparing)
            preparing.pause();
    });
    call->start();
    auth->select("account-a");
    call->start_call("luotianyi");
    await([&] {
        return call->state().status == CallState::Active;
    });
    const std::vector<std::byte> pcm(320);
    {
        std::unique_lock lock(session->mutex);
        audio->inject_input_pcm(pcm, 16000);
    }
    await([&] {
        return uploads == 1;
    });

    // Refresh is the same identity and must leave an active capture usable.
    const auto generation = session->generation.load();
    auth->refresh_message_token("message-account-a").get();
    REGRESSION_CHECK(session->generation == generation);
    {
        std::unique_lock lock(session->mutex);
        audio->inject_input_pcm(pcm, 16000);
    }
    await([&] {
        return uploads == 2;
    });

    // A different thread owns the auth barrier while the backend holds its
    // callback mutex. All accepted samples must arrive, in order, after unlock.
    std::vector<std::byte> expected(2 * pcm.size());
    std::vector<std::vector<std::byte>> patterns;
    for (unsigned block = 0; block < 5; ++block) {
        auto& pattern = patterns.emplace_back(4800 + block * 2);
        for (std::size_t i = 0; i < pattern.size(); ++i)
            pattern[i] = std::byte((i * 31 + block * 47) & 255);
        expected.insert(expected.end(), pattern.begin(), pattern.end());
    }
    std::unique_lock identity_lock(session->mutex);
    auto injection = std::async(std::launch::async, [&] {
        for (const auto& pattern : patterns)
            audio->inject_input_pcm(pattern, 16000);
    });
    const auto ready = injection.wait_for(500ms);
    REGRESSION_CHECK(uploads == 2); // The consumer cannot send through the held barrier.
    identity_lock.unlock();
    injection.get();
    REGRESSION_CHECK(ready == std::future_status::ready);
    await([&] {
        std::lock_guard lock(received_mutex);
        return received_pcm.size() == expected.size();
    });
    {
        std::lock_guard lock(received_mutex);
        REGRESSION_CHECK(received_pcm == expected);
    }

    // Leave one unacknowledged frame, then pause the serial consumer inside a
    // reentrant event subscriber. Queued PCM and Resume must both be rejected.
    drop_next = true;
    audio->inject_input_pcm(pcm, 16000);
    await([&] {
        return !drop_next.load();
    });
    consumer.arm();
    events.publish(CallControlEvent{"mute", false});
    consumer.wait();
    call->resume_call("identity-call");
    const auto binary_before = binary_received.load();
    for (const auto& pattern : patterns)
        audio->inject_input_pcm(pattern, 16000);
    const auto uploads_before = uploads.load();
    REGRESSION_CHECK(binary_received == binary_before);
    auto saved = audio->saved_callback();
    REGRESSION_CHECK(saved);
    const auto connections_before = opens.load();
    auth->select("account-b");
    saved(pcm); // A delayed callback cannot be reinterpreted as B capture.
    await([&] {
        return !audio->capturing();
    });
    consumer.release();
    await([&] {
        return call->state().status == CallState::Ended;
    });
    REGRESSION_CHECK(call->state().reason == "authentication_changed");
    REGRESSION_CHECK(opens == connections_before && resumes == 0 && uploads == uploads_before);
    bool rejected{};
    try {
        call->resume_call("identity-call");
    } catch (const std::runtime_error&) {
        rejected = true;
    }
    REGRESSION_CHECK(rejected);

    // Server has accepted a socket but has not delivered system_ready yet.
    handshake.arm();
    call->start_call("luotianyi");
    handshake.wait();
    const auto auth_before = authentications.load();
    auth->select("account-c");
    handshake.release();
    await([&] {
        return call->state().status == CallState::Ended;
    });
    REGRESSION_CHECK(authentications == auth_before && resumes == 0);

    // An identity change inside Preparing's synchronous event invalidates
    // both the queued old Start and the connection submission after publish.
    preparing.arm();
    call->start_call("luotianyi");
    preparing.wait();
    call->start_call("luotianyi");
    const auto before_start = opens.load();
    auth->select("account-d");
    preparing.release();
    await([&] {
        return call->state().status == CallState::Ended;
    });
    std::this_thread::sleep_for(250ms);
    REGRESSION_CHECK(opens == before_start && authentications == auth_before && resumes == 0);

    // A retired callback from A must not stop or upload through the new D call.
    call->start_call("luotianyi");
    await([&] {
        return call->state().status == CallState::Active;
    });
    saved(pcm);
    REGRESSION_CHECK(audio->capturing());
    REGRESSION_CHECK(uploads == uploads_before);
    consumer.arm();
    events.publish(CallControlEvent{"mute", false});
    consumer.wait();
    for (const auto& pattern : patterns)
        audio->inject_input_pcm(pattern, 16000);
    auth->logout();
    audio->inject_input_pcm(pcm, 16000);
    // The supervision timer stops the backend even while the consumer cannot
    // progress. No queue lock may be held across synchronous Call events.
    await([&] {
        return !audio->capturing();
    });
    REGRESSION_CHECK(uploads == uploads_before && binary_received == binary_before);
    consumer.release();
    await([&] {
        return call->state().status == CallState::Ended && !audio->capturing();
    });
    REGRESSION_CHECK(call->state().reason == "authentication_changed" && resumes == 0);
    REGRESSION_CHECK(uploads == uploads_before && binary_received == binary_before);

    // Exercise byte and entry limits independently while the serial consumer
    // is paused. Saturation must report a terminal error, never silently lose
    // audio and leave the call active. Include malformed PCM and then prove
    // that a fresh capture has its full budget again.
    std::atomic<int> uplink_errors{};
    auto alerts = events.subscribe<SystemAlertEvent>([&](const auto& event) {
        if (event.message == "call capture/uplink failed")
            ++uplink_errors;
    });
    for (const std::size_t block_bytes : {4096u, 2u, 3u}) {
        auth->select("account-d");
        call->start_call("luotianyi");
        await([&] {
            return call->state().status == CallState::Active;
        });
        consumer.arm();
        events.publish(CallControlEvent{"mute", false});
        consumer.wait();
        const auto before = binary_received.load();
        const auto errors_before = uplink_errors.load();
        const std::vector<std::byte> pattern(block_bytes, std::byte{0x5a});
        for (unsigned i = 0; i < 1100; ++i)
            audio->inject_input_pcm(pattern, 16000);
        consumer.release();
        await([&] {
            return call->state().status == CallState::Ended && !audio->capturing();
        });
        REGRESSION_CHECK(call->state().reason == "uplink_error");
        REGRESSION_CHECK(uplink_errors > errors_before && binary_received == before);
    }
    call->start_call("luotianyi");
    await([&] {
        return call->state().status == CallState::Active;
    });
    const auto before_recovered = uploads.load();
    audio->inject_input_pcm(pcm, 16000);
    await([&] {
        return uploads == before_recovered + 1;
    });
    call->stop();
    server.stop();
    std::cout << "call identity/callback barrier regression: PASS\n";
}
