/**
 * 依赖内核模块管理器与聊天 UI 服务，验证消息时间戳、发送状态和错误字段映射。
 */
#include <agentluo/support/module_config.hpp>
#include <agentluo/contracts/ui_action.hpp>
#include <agentluo/contracts/message.hpp>
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/chat.hpp>
#include <agentluo/contracts/sync.hpp>
#include <agentluo/contracts/system.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <cstdint>
#include <future>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#include <agentluo/kernel/module_manager.hpp>
#include "kernel_control_fixture.hpp"
#include <chrono>
#include <filesystem>
#include <fstream>
#include <gtest/gtest.h>
#include <mutex>
#include <thread>

namespace {
using namespace agentluo;
using namespace std::chrono_literals;

// 通过可控 future 测试真实 GUI 工作线程和 EventBus，不打开任何网络套接字。
class ControlledChat final : public IChatService {
    EventBus& events_;
    mutable std::mutex mutex_;
    std::shared_ptr<std::promise<Json>> pending_;
    ChatMessageItem current_;
    unsigned sequence_{};
    std::future<Json> begin(std::string type, std::string text, std::string id, bool publish) {
        ChatMessageItem message;
        std::future<Json> result;
        {
            std::lock_guard lock(mutex_);
            if (id.empty())
                id = "provider-" + std::to_string(++sequence_);
            current_ = {};
            current_.uuid = current_.client_msg_id = id;
            current_.role = "user";
            current_.type = std::move(type);
            current_.text = std::move(text);
            current_.timestamp = 1234.5;
            current_.delivery_state = "sending";
            pending_ = std::make_shared<std::promise<Json>>();
            result = pending_->get_future();
            message = current_;
        }
        if (publish)
            events_.publish(ChatMessageReceivedEvent{std::move(message), false});
        return result;
    }

  public:
    bool throw_immediately{};
    explicit ControlledChat(EventBus& events) : events_(events) {
    }
    void connect() override {
    }
    void disconnect() override {
    }
    bool chat_ready() const override {
        return true;
    }
    std::future<Json> send_text(std::string text, std::string id, bool) override {
        if (throw_immediately)
            throw std::runtime_error("synchronous send failure");
        return begin("text", std::move(text), std::move(id), false);
    }
    std::future<Json> send_image(std::vector<std::byte>, std::string) override {
        return begin("image", "", {}, true);
    }
    std::future<Json> send_image(Json, std::string id) override {
        return begin("image", "", std::move(id), true);
    }
    std::future<Json> send_voice(Json, std::string id) override {
        return begin("voice", "", std::move(id), true);
    }
    std::future<Json> send_voice_pcm(std::vector<std::byte>, int) override {
        return begin("voice", "", {}, true);
    }
    void send_touch(std::string) override {
    }
    void send_typing(std::size_t) override {
    }
    std::future<Json> prepare_call_switch(std::string) override {
        throw std::logic_error("unused");
    }
    void send_llm_response(const Json&) override {
    }
    bool pending() const {
        std::lock_guard lock(mutex_);
        return bool(pending_);
    }
    ChatMessageItem message() const {
        std::lock_guard lock(mutex_);
        return current_;
    }
    void finish(bool success, Json result = {{"ok", true}}) {
        std::shared_ptr<std::promise<Json>> promise;
        {
            std::lock_guard lock(mutex_);
            promise = std::move(pending_);
        }
        if (!promise)
            return;
        if (success)
            promise->set_value(std::move(result));
        else
            promise->set_exception(std::make_exception_ptr(std::runtime_error("controlled send failure")));
    }
};

class MessageMeta : public ::testing::Test {
  protected:
    std::filesystem::path root;
    EventBus events;
    ServiceRegistry services;
    ModuleManager manager{events, services, AGENTLUO_TEST_MODULE_DIR, agentluo::validate_contracts_abi};
    test::KernelControlFixture control_host{manager, services};
    std::shared_ptr<ControlledChat> chat;
    std::shared_ptr<IUiActionService> gui;
    void SetUp() override {
        root = std::filesystem::temp_directory_path() /
               ("agentluo-message-meta-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
        ASSERT_TRUE(std::filesystem::create_directory(root));
        std::filesystem::create_directory(root / "config");
        RuntimePaths paths;
        paths.config_dir = (root / "config").string();
        paths.data_dir = (root / "data").string();
        manager.set_runtime_paths(paths);
        chat = std::make_shared<ControlledChat>(events);
        services.register_service<IChatService>(chat);
        ASSERT_TRUE(manager.load_module({"display_sdl2", {}, agentluo::encode_module_config({{"headless_test", true}})})) << manager.last_error();
        ASSERT_TRUE(manager.load_module({"ui_shell"})) << manager.last_error();
        gui = services.find<IUiActionService>();
        ASSERT_TRUE(gui);
    }
    void TearDown() override {
        if (chat)
            chat->finish(false);
        manager.unload_all();
        gui.reset();
        services.unregister_service<IChatService>();
        chat.reset();
        manager.tick_all(0);
        std::error_code ec;
        if (!root.empty())
            std::filesystem::remove_all(root, ec);
    }
    template <class Fn> bool until(Fn fn) {
        const auto deadline = std::chrono::steady_clock::now() + 2s;
        while (!fn() && std::chrono::steady_clock::now() < deadline)
            std::this_thread::yield();
        return fn();
    }
    Json messages() const {
        return gui->snapshot().at("messages");
    }
    Json get(std::future<Json>& future) {
        if (!until([&] {
                return future.wait_for(0ms) == std::future_status::ready;
            }))
            throw std::runtime_error("message action timeout");
        return future.get();
    }
    std::future<Json> send(std::string text = "hello", Json extra = Json::object()) {
        extra["text"] = std::move(text);
        return gui->submit("chat.send_text", std::move(extra));
    }
    void echo(std::string uuid = "server-uuid") {
        auto message = chat->message();
        message.uuid = std::move(uuid);
        message.delivery_state.clear();
        message.chat_index = 42;
        message.timestamp = 1700000000.25;
        events.publish(ChatMessageReceivedEvent{std::move(message), true});
    }
};

TEST_F(MessageMeta, SerializationPreservesFiveFieldsAndExposesTimestamp) {
    ChatMessageItem message;
    message.uuid = "known";
    message.chat_index = 7;
    message.role = "assistant";
    message.type = "text";
    message.text = "reply";
    message.timestamp = 1700000000.5;
    events.publish(ChatMessageReceivedEvent{message, true});
    const auto snapshot = gui->snapshot();
    EXPECT_TRUE(snapshot.at("services").contains("call"));
    EXPECT_TRUE(snapshot.at("call").is_object());
    const auto& rows = snapshot.at("messages");
    ASSERT_EQ(rows.size(), 1u);
    const auto& row = rows[0];
    EXPECT_EQ(row.at("uuid").get<std::string>(), message.uuid);
    EXPECT_TRUE(row.at("index").is_number_integer());
    EXPECT_EQ(row.at("index").get<std::int64_t>(), 7);
    EXPECT_EQ(row.at("role").get<std::string>(), message.role);
    EXPECT_EQ(row.at("type").get<std::string>(), message.type);
    EXPECT_EQ(row.at("text").get<std::string>(), message.text);
    EXPECT_DOUBLE_EQ(row.at("timestamp").get<double>(), message.timestamp);
    EXPECT_EQ(row.at("state").get<std::string>(), "");
}

TEST_F(MessageMeta, SendingThenSuccessfulFutureKeepsSingleRow) {
    auto future = send();
    ASSERT_TRUE(until([&] {
        return chat->pending();
    }));
    auto rows = messages();
    ASSERT_EQ(rows.size(), 1u);
    EXPECT_EQ(rows[0].at("state").get<std::string>(), "sending");
    EXPECT_GT(rows[0].at("timestamp").get<double>(), 0);
    EXPECT_EQ(rows[0].at("client_msg_id").get<std::string>(), chat->message().client_msg_id);
    chat->finish(true);
    EXPECT_TRUE(get(future).at("ok").get<bool>());
    rows = messages();
    ASSERT_EQ(rows.size(), 1u);
    EXPECT_EQ(rows[0].at("state").get<std::string>(), "sent");
    echo();
    rows = messages();
    ASSERT_EQ(rows.size(), 1u);
    EXPECT_EQ(rows[0].at("uuid").get<std::string>(), "server-uuid");
    EXPECT_FALSE(rows[0].contains("error"));
}

TEST_F(MessageMeta, FailedFutureAndSynchronousThrowHavePerMessageErrors) {
    auto future = send();
    ASSERT_TRUE(until([&] {
        return chat->pending();
    }));
    chat->finish(false);
    EXPECT_THROW(get(future), std::runtime_error);
    auto rows = messages();
    ASSERT_EQ(rows.size(), 1u);
    EXPECT_EQ(rows[0].at("state").get<std::string>(), "failed");
    EXPECT_EQ(rows[0].at("error").get<std::string>(), "controlled send failure");
    chat->throw_immediately = true;
    auto immediate = send("second");
    EXPECT_THROW(get(immediate), std::runtime_error);
    rows = messages();
    ASSERT_EQ(rows.size(), 2u);
    EXPECT_EQ(rows[1].at("state").get<std::string>(), "failed");
    EXPECT_EQ(rows[1].at("error").get<std::string>(), "synchronous send failure");
}

TEST_F(MessageMeta, EchoBeforeFailedFutureWinsAndDuplicateEchoMerges) {
    auto future = send();
    ASSERT_TRUE(until([&] {
        return chat->pending();
    }));
    echo();
    echo();
    auto rows = messages();
    ASSERT_EQ(rows.size(), 1u);
    EXPECT_EQ(rows[0].at("state").get<std::string>(), "sent");
    EXPECT_DOUBLE_EQ(rows[0].at("timestamp").get<double>(), 1700000000.25);
    chat->finish(false);
    EXPECT_THROW(get(future), std::runtime_error);
    rows = messages();
    ASSERT_EQ(rows.size(), 1u);
    EXPECT_EQ(rows[0].at("state").get<std::string>(), "sent");
    EXPECT_FALSE(rows[0].contains("error"));
}

TEST_F(MessageMeta, RetryUsesSameClientIdAndSameBubble) {
    auto future = send();
    ASSERT_TRUE(until([&] {
        return chat->pending();
    }));
    const auto original = chat->message();
    chat->finish(false);
    EXPECT_THROW(get(future), std::runtime_error);
    const auto uuid = messages()[0].at("uuid").get<std::string>();
    auto retry = send("hello", {{"retry_of", uuid}});
    ASSERT_TRUE(until([&] {
        return chat->pending();
    }));
    EXPECT_EQ(chat->message().client_msg_id, original.client_msg_id);
    auto rows = messages();
    ASSERT_EQ(rows.size(), 1u);
    EXPECT_EQ(rows[0].at("state").get<std::string>(), "sending");
    EXPECT_FALSE(rows[0].contains("error"));
    chat->finish(true);
    get(retry);
    rows = messages();
    ASSERT_EQ(rows.size(), 1u);
    EXPECT_EQ(rows[0].at("state").get<std::string>(), "sent");
    echo();
    ASSERT_EQ(messages().size(), 1u);
    auto invalid = send("changed", {{"retry_of", "missing"}});
    EXPECT_THROW(get(invalid), std::runtime_error);
    EXPECT_EQ(messages().size(), 1u);
}

TEST_F(MessageMeta, EmptyKeysStayDistinctAndOldestRowsAreEvictedAtTwoHundred) {
    for (int i = 0; i < 205; ++i) {
        ChatMessageItem message;
        message.uuid = "server-" + std::to_string(i);
        message.text = std::to_string(i);
        events.publish(ChatMessageReceivedEvent{std::move(message), true});
    }
    auto rows = messages();
    ASSERT_EQ(rows.size(), 200u);
    EXPECT_EQ(rows.front().at("uuid").get<std::string>(), "server-5");
    EXPECT_EQ(rows.back().at("uuid").get<std::string>(), "server-204");
    ChatMessageItem update;
    update.uuid = "server-204";
    update.text = "updated";
    events.publish(ChatMessageReceivedEvent{std::move(update), true});
    rows = messages();
    ASSERT_EQ(rows.size(), 200u);
    EXPECT_EQ(rows.back().at("text").get<std::string>(), "updated");
}

TEST_F(MessageMeta, ImageProviderGeneratedIdBindsAndLateLocalCompletionPreservesServerFields) {
    const auto image = root / "sample.png";
    {
        std::ofstream out(image, std::ios::binary);
        out << "test image bytes";
    }
    auto future = gui->submit("chat.send_image", {{"path", image.string()}});
    ASSERT_TRUE(until([&] {
        return chat->pending() && messages().size() == 1u &&
               messages()[0].value("client_msg_id", std::string{}) == chat->message().client_msg_id;
    }));
    const auto sent = chat->message();
    echo("image-uuid");
    auto completion = sent;
    completion.delivery_state = "sent";
    events.publish(ChatMessageReceivedEvent{completion, true});
    chat->finish(true);
    get(future);
    const auto rows = messages();
    ASSERT_EQ(rows.size(), 1u);
    EXPECT_EQ(rows[0].at("uuid").get<std::string>(), "image-uuid");
    EXPECT_EQ(rows[0].at("index").get<std::int64_t>(), 42);
    EXPECT_EQ(rows[0].at("state").get<std::string>(), "sent");
}

TEST_F(MessageMeta, InvalidImageAndMissingRecordingAudioFailTheirRows) {
    auto image = gui->submit("chat.send_image", {{"path", (root / "missing.png").string()}});
    EXPECT_THROW(get(image), std::runtime_error);
    auto recording = gui->submit("chat.send_recording", Json::object());
    EXPECT_THROW(get(recording), std::runtime_error);
    const auto rows = messages();
    ASSERT_EQ(rows.size(), 2u);
    for (const auto& row : rows) {
        EXPECT_EQ(row.at("state").get<std::string>(), "failed");
        EXPECT_FALSE(row.at("error").get<std::string>().empty());
    }
}

TEST_F(MessageMeta, ResetWhileFuturePendingDoesNotResurrectEvictedLocalRow) {
    auto future = send();
    ASSERT_TRUE(until([&] {
        return chat->pending();
    }));
    events.publish(CacheResetEvent{"old", "new"});
    ASSERT_TRUE(messages().empty());
    chat->finish(true);
    get(future);
    EXPECT_TRUE(messages().empty());
}
}
