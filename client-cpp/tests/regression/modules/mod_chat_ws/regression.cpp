/**
 * 独立可控服务回归：真实聊天 WebSocket，内存同步存储，以及身份切换和冷启动恢复屏障。
 */
#include "auth/test_auth.hpp"
#include "chat_service.hpp"
#include "wire.hpp"
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/base.hpp>
#include <agentluo/contracts/chat.hpp>
#include <agentluo/contracts/json.hpp>
#include <agentluo/contracts/media.hpp>
#include <agentluo/contracts/message.hpp>
#include <agentluo/contracts/sync.hpp>
#include <agentluo/contracts/system.hpp>
#include <agentluo/kernel/module.hpp>
#include <agentluo/support/async_service.hpp>
#include <agentluo/support/audio_format.hpp>
#include <agentluo/support/auth/session.hpp>
#include <cstddef>
#include <cstdint>
#include <future>
#include <ixwebsocket/IXConnectionState.h>
#include <ixwebsocket/IXNetSystem.h>
#include <ixwebsocket/IXWebSocketServer.h>
#include <map>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#include "regression_check.hpp"
#include <iostream>

using namespace agentluo;
using namespace agentluo::chat::detail;
using namespace std::chrono_literals;

namespace {
class TestSync final : public ISyncService {
    std::shared_ptr<IAuthService> auth_;
    std::shared_ptr<auth_session::State> session_;
    std::mutex mutex_;
    std::map<std::string, std::vector<PendingRequest>> requests_;
    std::mutex barrier_mutex_;
    std::condition_variable barrier_;
    bool hold_put_{}, put_entered_{}, release_put_{};
    ServiceExecutor executor_;
    template <class Result> static auto ready(Result value) {
        std::promise<Result> promise;
        promise.set_value(std::move(value));
        return promise.get_future();
    }
    static auto done() {
        std::promise<void> promise;
        promise.set_value();
        return promise.get_future();
    }
    template <class Operation> auto submit(Operation operation) {
        const auto snapshot = auth_session::capture(*auth_, session_);
        return executor_.submit([this, snapshot, operation = std::move(operation)]() mutable {
            // 真正的跨执行器锁序：chat 等待本 future，本 worker 必须取得同一身份锁。
            // 有界诊断只用于让旧实现明确失败，避免失败测试永久卡在 stop/join。
            std::unique_lock session_lock(session_->mutex, std::defer_lock);
            const auto deadline = Clock::now() + 2s;
            while (!session_lock.try_lock()) {
                if (Clock::now() >= deadline) {
                    std::cerr << "CHAT_SESSION_LOCK_ORDER_VIOLATION\n";
                    ++lock_order_failures;
                    throw std::runtime_error("chat held auth_session mutex while waiting for sync worker");
                }
                std::this_thread::sleep_for(1ms);
            }
            auth_session::require(*auth_, *session_, snapshot);
            return operation(snapshot.tokens.user_id, session_lock);
        });
    }

  public:
    std::atomic<int> sync_failures{1};
    std::atomic<int> lock_order_failures{}, synchronizations{}, listings{}, removals{}, commits{}, media_stores{};
    std::atomic<bool> fail_put{};
    TestSync(std::shared_ptr<IAuthService> auth, std::shared_ptr<auth_session::State> session)
        : auth_(std::move(auth)), session_(std::move(session)) {
    }
    ~TestSync() override {
        executor_.stop();
    }
    void hold_next_put() {
        std::lock_guard lock(barrier_mutex_);
        hold_put_ = true;
        put_entered_ = release_put_ = false;
    }
    void wait_put() {
        std::unique_lock lock(barrier_mutex_);
        REGRESSION_CHECK(barrier_.wait_for(lock, 5s, [&] {
            return put_entered_;
        }));
    }
    void release_put() {
        {
            std::lock_guard lock(barrier_mutex_);
            release_put_ = true;
        }
        barrier_.notify_all();
    }
    std::future<Json> synchronize() override {
        return submit([&](const auto&, auto&) {
            if (sync_failures.fetch_sub(1) > 0)
                throw std::runtime_error("controlled sync failure");
            ++synchronizations;
            return Json{{"history_epoch", "epoch"}};
        });
    }
    std::future<void> put_pending(PendingRequest request) override {
        if (request.request_id == "cold" && fail_put.exchange(false))
            throw std::runtime_error("controlled pending storage failure");
        return submit([this, request = std::move(request)](const auto& user, auto& session_lock) mutable {
            {
                std::lock_guard lock(mutex_);
                auto& requests = requests_[user];
                if (std::none_of(requests.begin(), requests.end(), [&](const auto& old) {
                        return old.request_id == request.request_id;
                    }))
                    requests.push_back(std::move(request));
            }
            // 模拟 A 的提交已经成功，但返回 future 前发生账号切换；chat 仍须复验代次。
            session_lock.unlock();
            std::unique_lock lock(barrier_mutex_);
            if (std::exchange(hold_put_, false)) {
                put_entered_ = true;
                barrier_.notify_all();
                REGRESSION_CHECK(barrier_.wait_for(lock, 5s, [&] {
                    return release_put_;
                }));
            }
        });
    }
    std::future<void> confirm_pending(std::string id, Json receipt) override {
        return submit([this, id = std::move(id), receipt = std::move(receipt)](const auto& user, auto&) {
            std::lock_guard lock(mutex_);
            for (auto& request : requests_[user])
                if (request.request_id == id)
                    request.receipt = receipt;
        });
    }
    std::future<std::vector<PendingRequest>> list_pending() override {
        return submit([this](const auto& user, auto&) {
            std::lock_guard lock(mutex_);
            ++listings;
            return requests_[user];
        });
    }
    std::future<void> remove_pending(std::string id) override {
        return submit([this, id = std::move(id)](const auto& user, auto&) {
            std::lock_guard lock(mutex_);
            std::erase_if(requests_[user], [&](const auto& request) {
                return request.request_id == id;
            });
            ++removals;
        });
    }
    std::future<HistoryPage> fetch_page(std::optional<std::int64_t>, std::size_t) override {
        return ready(HistoryPage{});
    }
    std::future<void> apply_committed_message(std::string, std::int64_t, ChatMessageItem) override {
        return submit([this](const auto&, auto&) {
            ++commits;
        });
    }
    std::future<std::string> store_media(std::string, std::string, std::vector<std::byte>, std::string) override {
        return submit([this](const auto&, auto&) {
            ++media_stores;
            return std::string{};
        });
    }
    std::future<std::string> get_media_path(std::string, std::string) override {
        return ready(std::string{});
    }
    std::future<std::string> fetch_media_if_needed(std::string, std::string) override {
        return ready(std::string{});
    }
    std::future<std::vector<ChatMessageItem>> cached_history(std::int64_t, std::size_t) override {
        return ready(std::vector<ChatMessageItem>{});
    }
    std::future<MediaCacheStats> cache_stats() override {
        return ready(MediaCacheStats{});
    }
    std::future<void> set_cache_quota_mib(std::uint64_t) override {
        return done();
    }
    std::future<void> prune_cache(std::string) override {
        return done();
    }
};
template <class Predicate> void await(Predicate predicate) {
    const auto deadline = Clock::now() + 12s;
    while (!predicate()) {
        if (Clock::now() > deadline)
            throw std::runtime_error("regression barrier timeout");
        std::this_thread::sleep_for(5ms);
    }
}
void assert_session_available(const std::shared_ptr<auth_session::State>& session) {
    bool acquired = false;
    std::thread probe([&] {
        const auto deadline = Clock::now() + 2s;
        while (Clock::now() < deadline) {
            if (session->mutex.try_lock()) {
                acquired = true;
                session->mutex.unlock();
                break;
            }
            std::this_thread::sleep_for(1ms);
        }
    });
    probe.join();
    REGRESSION_CHECK(acquired && "chat event subscriber must run outside auth_session mutex");
}
} // 匿名命名空间

int main() {
    ix::initNetSystem();
    ix::WebSocketServer server(0, "127.0.0.1");
    std::mutex frames_mutex;
    std::map<std::string, std::string> users;
    std::vector<std::pair<std::string, Json>> frames;
    std::atomic<bool> acknowledge{true};
    std::condition_variable handshake_barrier;
    bool hold_handshake{}, handshake_entered{}, release_handshake{};
    std::string retired_connection;
    server.setOnClientMessageCallback([&](auto connection, ix::WebSocket& socket, const auto& message) {
        const auto key = connection->getId();
        if (message->type == ix::WebSocketMessageType::Open) {
            {
                std::unique_lock lock(frames_mutex);
                if (hold_handshake) {
                    hold_handshake = false;
                    handshake_entered = true;
                    retired_connection = key;
                    handshake_barrier.notify_all();
                    REGRESSION_CHECK(handshake_barrier.wait_for(lock, 5s, [&] {
                        return release_handshake;
                    }));
                }
            }
            socket.sendText(Json{{"type", "system_ready"}}.dump());
            return;
        }
        if (message->type != ix::WebSocketMessageType::Message)
            return;
        const auto frame = Json::parse(message->str);
        const auto type = frame.value("type", "");
        if (type == "user_auth") {
            {
                std::lock_guard lock(frames_mutex);
                users[key] = frame.at("payload").at("username");
            }
            socket.sendText(Json{{"type", "auth_ok"}}.dump());
            socket.sendText(Json{{"type", "chat.ready"}}.dump());
        } else if (type == "user_text") {
            {
                std::lock_guard lock(frames_mutex);
                frames.emplace_back(users.at(key), frame);
            }
            if (acknowledge) {
                const bool rejected = frame.at("client_msg_id") == "rejected-b";
                socket.sendText(Json{{"type", "server_ack"},
                                     {"reply_to", frame.at("client_msg_id")},
                                     {"payload", {{"ok", !rejected}, {"retryable", false}}}}
                                    .dump());
            }
            if (frame.at("client_msg_id") == "new-b") {
                socket.sendText(Json{{"type", "history.changed"}, {"payload", Json::object()}}.dump());
                socket.sendText(Json{{"type", "message.committed"},
                                     {"payload",
                                      {{"history_epoch", "epoch"},
                                       {"latest_index", 1},
                                       {"item", {{"uuid", "committed-b"}, {"index", 1}}}}}}
                                    .dump());
                const std::vector<std::byte> pcm(32, std::byte{0});
                socket.sendText(Json{{"type", "agent_message"},
                                     {"payload",
                                      {{"uuid", "tts-b"},
                                       {"packet_sequence", 0},
                                       {"text", "reply-b"},
                                       {"audio", wire::base64(audio_format::wav(pcm, 16000, 1))},
                                       {"is_final_package", true}}}}
                                    .dump());
            }
        }
    });
    REGRESSION_CHECK(server.listen().first);
    server.start();
    const auto url = "http://127.0.0.1:" + std::to_string(server.getPort());
    EventBus events;
    ServiceRegistry services;
    auto session = std::make_shared<auth_session::State>();
    auto auth = std::make_shared<auth_session::TestAuth>(url, session);
    auth->select("account-a");
    auto sync = std::make_shared<TestSync>(auth, session);
    services.register_service<auth_session::State>(session);
    services.register_service<IAuthService>(auth);
    services.register_service<ISyncService>(sync);
    auto chat = std::make_unique<ChatService>(services, events, Json{{"ack_timeout_ms", 1000}});
    chat->start(true);
    await([&] {
        return chat->chat_ready();
    });
    await([&] {
        return sync->synchronizations > 0 || sync->lock_order_failures > 0;
    });
    REGRESSION_CHECK(sync->lock_order_failures == 0);
    auto delivery_events = events.subscribe<ChatMessageReceivedEvent>([&](const auto&) {
        assert_session_available(session);
    });
    auto ack_events = events.subscribe<ServerAckEvent>([&](const auto&) {
        assert_session_available(session);
    });
    auto connection_events = events.subscribe<ConnectionStateEvent>([&](const auto&) {
        assert_session_available(session);
    });
    acknowledge = false;
    auto old = chat->send_text("private-a", std::string("old-a"));
    auto queued = chat->send_text("queued-a", std::string("queued-a"));
    await([&] {
        std::lock_guard lock(frames_mutex);
        return !frames.empty();
    });
    auth->select("account-b");
    REGRESSION_CHECK(!chat->chat_ready());
    REGRESSION_CHECK(old.wait_for(3s) == std::future_status::ready);
    REGRESSION_CHECK(queued.wait_for(3s) == std::future_status::ready);
    for (auto* future : {&old, &queued}) {
        bool rejected = false;
        try {
            future->get();
        } catch (const std::runtime_error&) {
            rejected = true;
        }
        REGRESSION_CHECK(rejected);
    }
    acknowledge = true;
    await([&] {
        return chat->chat_ready();
    });
    REGRESSION_CHECK(chat->send_text("public-b", std::string("new-b")).get().at("ok") == true);
    await([&] {
        return (sync->commits > 0 && sync->media_stores > 0) || sync->lock_order_failures > 0;
    });
    REGRESSION_CHECK(sync->lock_order_failures == 0);
    {
        std::lock_guard lock(frames_mutex);
        for (const auto& [user, frame] : frames)
            if (user == "account-b")
                REGRESSION_CHECK(frame.at("client_msg_id") == "new-b");
    }
    auto rejected = chat->send_text("reject", std::string("rejected-b"));
    REGRESSION_CHECK(rejected.wait_for(5s) == std::future_status::ready);
    bool nack = false;
    try {
        rejected.get();
    } catch (const ProtocolError&) {
        nack = true;
    }
    REGRESSION_CHECK(nack);
    REGRESSION_CHECK(sync->removals > 0);
    REGRESSION_CHECK(sync->lock_order_failures == 0);
    auth->logout();
    REGRESSION_CHECK(!chat->chat_ready());
    chat->stop();
    chat.reset();

    auth->select("account-a");
    const Json pending{{"type", "user_text"},
                       {"client_msg_id", "cold"},
                       {"client_created_at_ms", wire::now_ms()},
                       {"_auth_owner", {{"server", url}, {"user", "account-a"}}},
                       {"payload", {{"text", "cold"}, {"history_epoch", "epoch"}}}};
    sync->put_pending({"cold", "epoch", pending, nullptr}).get();
    sync->fail_put = true;
    auto foreign = pending;
    foreign["client_msg_id"] = "foreign";
    foreign["_auth_owner"]["user"] = "account-b";
    sync->put_pending({"foreign", "epoch", foreign, nullptr}).get();
    auto missing_timestamp = pending;
    missing_timestamp["client_msg_id"] = "missing_timestamp";
    missing_timestamp.erase("client_created_at_ms");
    sync->put_pending({"missing_timestamp", "epoch", missing_timestamp, nullptr}).get();
    auto expired = pending;
    expired["client_msg_id"] = "expired";
    expired["client_created_at_ms"] = wire::now_ms() - 300000;
    sync->put_pending({"expired", "epoch", expired, nullptr}).get();
    // 保留缓存与加密凭证恢复等价的账号信息，但首次握手前尚无可用 tokens。
    auth->select({});
    session->refresh_allowed = true;
    sync->sync_failures = 1;
    chat = std::make_unique<ChatService>(services, events, Json{{"ack_timeout_ms", 1000}});
    chat->start(true);
    await([&] {
        return chat->chat_ready();
    });
    await([&] {
        const auto pending_requests = sync->list_pending().get();
        return std::any_of(pending_requests.begin(),
                           pending_requests.end(),
                           [](const auto& request) {
                               return request.request_id == "cold" && !request.receipt.is_null();
                           }) &&
               std::none_of(pending_requests.begin(), pending_requests.end(), [](const auto& request) {
                   return request.request_id == "missing_timestamp" || request.request_id == "expired";
               });
    });
    {
        std::lock_guard lock(frames_mutex);
        REGRESSION_CHECK(std::none_of(frames.begin(), frames.end(), [](const auto& entry) {
            return entry.second.at("client_msg_id") == "foreign";
        }));
        REGRESSION_CHECK(std::count_if(frames.begin(), frames.end(), [](const auto& entry) {
                   return entry.second.at("client_msg_id") == "cold";
               }) == 1);
    }
    chat->stop();
    chat.reset();
    auth->select({});
    session->refresh_allowed = true;
    {
        std::lock_guard lock(frames_mutex);
        hold_handshake = true;
    }
    chat = std::make_unique<ChatService>(services, events, Json{{"ack_timeout_ms", 1000}});
    chat->start(true);
    {
        std::unique_lock lock(frames_mutex);
        REGRESSION_CHECK(handshake_barrier.wait_for(lock, 5s, [&] {
            return handshake_entered;
        }));
    }
    auth->select("account-b");
    {
        std::lock_guard lock(frames_mutex);
        release_handshake = true;
    }
    handshake_barrier.notify_all();
    await([&] {
        return chat->chat_ready();
    });
    {
        std::lock_guard lock(frames_mutex);
        REGRESSION_CHECK(!users.contains(retired_connection));
    }
    chat->stop();
    REGRESSION_CHECK(sync->lock_order_failures == 0);

    // 用提交完成屏障确定性覆盖 future 等待期间 A->B 和 A->B->A。
    for (const bool round_trip : {false, true}) {
        EventBus isolated_events;
        ServiceRegistry isolated_services;
        auto isolated_session = std::make_shared<auth_session::State>();
        auto isolated_auth = std::make_shared<auth_session::TestAuth>(url, isolated_session);
        isolated_auth->select("account-a");
        auto isolated_sync = std::make_shared<TestSync>(isolated_auth, isolated_session);
        isolated_sync->sync_failures = 0;
        isolated_services.register_service<auth_session::State>(isolated_session);
        isolated_services.register_service<IAuthService>(isolated_auth);
        isolated_services.register_service<ISyncService>(isolated_sync);
        ChatService isolated_chat(isolated_services, isolated_events, Json{{"ack_timeout_ms", 1000}});
        // 未连接时 epoch 为空，显式走 prepare_transaction 的 synchronize 分支。
        auto warmup = isolated_chat.send_text("warmup", std::string(round_trip ? "warm-aba" : "warm-ab"));
        await([&] {
            return isolated_sync->synchronizations > 0 || isolated_sync->lock_order_failures > 0;
        });
        REGRESSION_CHECK(isolated_sync->lock_order_failures == 0);
        isolated_chat.start(true);
        await([&] {
            return isolated_chat.chat_ready();
        });
        REGRESSION_CHECK(warmup.get().at("ok") == true);
        isolated_sync->hold_next_put();
        const std::string id = round_trip ? "completion-aba" : "completion-ab";
        auto stale = isolated_chat.send_text("private-a", id);
        isolated_sync->wait_put();
        isolated_chat.disconnect();
        isolated_auth->select("account-b");
        if (round_trip)
            isolated_auth->select("account-a");
        isolated_sync->release_put();
        REGRESSION_CHECK(stale.wait_for(5s) == std::future_status::ready);
        bool identity_rejected = false;
        try {
            stale.get();
        } catch (const std::runtime_error& error) {
            identity_rejected = std::string(error.what()) == "authentication identity changed";
        }
        REGRESSION_CHECK(identity_rejected);
        isolated_chat.stop();
        REGRESSION_CHECK(isolated_sync->lock_order_failures == 0);
        const auto remaining = isolated_sync->list_pending().get();
        if (!round_trip) {
            REGRESSION_CHECK(remaining.empty());
            isolated_auth->select("account-a");
            const auto original = isolated_sync->list_pending().get();
            REGRESSION_CHECK(std::any_of(original.begin(), original.end(), [&](const auto& request) {
                return request.request_id == id && request.receipt.is_null();
            }));
        } else
            REGRESSION_CHECK(std::any_of(remaining.begin(), remaining.end(), [&](const auto& request) {
                return request.request_id == id && request.receipt.is_null();
            }));
        std::lock_guard lock(frames_mutex);
        REGRESSION_CHECK(std::none_of(frames.begin(), frames.end(), [&](const auto& entry) {
            return entry.second.at("client_msg_id") == id;
        }));
    }
    server.stop();
    std::cout << "chat identity regression: PASS\n";
}
