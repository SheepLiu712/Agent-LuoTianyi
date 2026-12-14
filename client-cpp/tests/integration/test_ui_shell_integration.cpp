/**
 * 依赖调试界面与内置插件测试夹具，验证 UI 服务、动作分发和模块卸载行为。
 */
#include <agentluo/support/module_config.hpp>
#include <agentluo/contracts/ui_action.hpp>
#include <agentluo/contracts/live2d.hpp>
#include <agentluo/contracts/render_overlay.hpp>
#include <agentluo/contracts/message.hpp>
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/base.hpp>
#include <agentluo/contracts/chat.hpp>
#include <agentluo/contracts/data_transfer.hpp>
#include <agentluo/contracts/dynamics.hpp>
#include <agentluo/contracts/local_ux.hpp>
#include <agentluo/contracts/media.hpp>
#include <agentluo/contracts/sync.hpp>
#include <agentluo/contracts/system.hpp>
#include <agentluo/contracts/json.hpp>
#include <agentluo/kernel/kernel_events.hpp>
#include <cstddef>
#include <cstdint>
#include <future>
#include <optional>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#include "mod_ui_shell/builtin_plugins/builtin_plugins.hpp"
#include "mod_ui_shell/include/ui_shell/action_bridge.hpp"
#include "mod_ui_shell/include/ui_shell/chat_window.hpp"
#include <agentluo/kernel/module_manager.hpp>
#include "kernel_control_fixture.hpp"
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdlib>
#include <dlfcn.h>
#include <filesystem>
#include <fstream>
#include <gtest/gtest.h>
#include <new>
#include <map>
#include <thread>

namespace ui_action_allocation_probe {
thread_local std::size_t* largest{};
}
// 只在显式观测区间统计当前线程的分配，确定性检出“先复制全文再裁剪”。
void* operator new(std::size_t size) {
    if (auto memory = std::malloc(std::max<std::size_t>(size, 1))) {
        if (auto* largest = ui_action_allocation_probe::largest)
            *largest = std::max(*largest, size);
        return memory;
    }
    throw std::bad_alloc();
}
void* operator new[](std::size_t size) {
    return ::operator new(size);
}
void operator delete(void* memory) noexcept {
    std::free(memory);
}
void operator delete[](void* memory) noexcept {
    std::free(memory);
}
void operator delete(void* memory, std::size_t) noexcept {
    std::free(memory);
}
void operator delete[](void* memory, std::size_t) noexcept {
    std::free(memory);
}

namespace {
using namespace agentluo;
using namespace std::chrono_literals;
template <class T> std::future<T> ready(T value) {
    std::promise<T> p;
    p.set_value(std::move(value));
    return p.get_future();
}
std::future<void> done() {
    std::promise<void> p;
    p.set_value();
    return p.get_future();
}
template <class T> std::future<T> agreement_error() {
    std::promise<T> p;
    p.set_exception(std::make_exception_ptr(ProtocolError(403, {{"code", "AGREEMENT_REQUIRED"}})));
    return p.get_future();
}
class TestAuth final : public IAuthService {
  public:
    bool accepted{};
    int documents{}, logins{}, registrations{};
    Json acceptance, registration;
    std::string auto_user, auto_token;
    std::future<AuthTokens> login(std::string, std::string, std::string) override {
        ++logins;
        return accepted ? ready(AuthTokens{"secret-login", "secret-message", "tester"}) : agreement_error<AuthTokens>();
    }
    std::future<AuthTokens> auto_login(std::string user, std::string token) override {
        auto_user = std::move(user);
        auto_token = std::move(token);
        return login(server_url(), "tester", "pw");
    }
    std::shared_future<AuthTokens> refresh_message_token(std::string) override {
        return login(server_url(), "tester", "pw").share();
    }
    std::string server_url() const override {
        return "http://test";
    }
    std::future<Json> register_account(Json request) override {
        ++registrations;
        registration = request;
        return request.value("accepted", false) && request.value("agreement_version", "") == "v5"
                   ? ready(Json{{"user_id", "tester"}})
                   : agreement_error<Json>();
    }
    std::future<Json> reset_account(Json) override {
        return ready(Json{{"ok", true}});
    }
    std::future<Json> get_agreement_policy() override {
        return ready(Json{{"require_acceptance", true}});
    }
    std::future<AgreementDocument> agreement() override {
        ++documents;
        return ready(AgreementDocument{"v5", "请阅读协议", "hash", Json::object()});
    }
    std::future<void> accept_agreement(Json a) override {
        acceptance = std::move(a);
        accepted = true;
        return done();
    }
    std::optional<AuthTokens> tokens() const override {
        return AuthTokens{"secret-login", "secret-message", "tester"};
    }
    void logout() override {
    }
};
class TestChat final : public IChatService {
  public:
    std::atomic<int> sends{};
    std::shared_ptr<std::promise<Json>> delayed;
    std::string last_text;
    void connect() override {
    }
    void disconnect() override {
    }
    bool chat_ready() const override {
        return true;
    }
    std::future<Json> send_text(std::string text, std::string, bool) override {
        last_text = std::move(text);
        ++sends;
        if (delayed)
            return delayed->get_future();
        return ready(Json{{"ok", true}});
    }
    std::future<Json> send_image(std::vector<std::byte>, std::string) override {
        return ready(Json::object());
    }
    std::future<Json> send_image(Json, std::string) override {
        return ready(Json::object());
    }
    void send_touch(std::string) override {
    }
    void send_typing(std::size_t) override {
    }
    std::future<Json> send_voice(Json, std::string) override {
        return ready(Json::object());
    }
    std::future<Json> send_voice_pcm(std::vector<std::byte>, int) override {
        return ready(Json::object());
    }
    std::future<Json> prepare_call_switch(std::string) override {
        return ready(Json::object());
    }
    void send_llm_response(const Json&) override {
    }
};
class TestSync final : public ISyncService {
  public:
    int error{}, fetch_error{}, cached_error{}, cached_calls{};
    std::size_t text_bytes{};
    std::uint64_t quota{512};
    std::future<Json> synchronize() override {
        if (error == -1)
            throw std::runtime_error("offline");
        if (error)
            throw ProtocolError(error, {{"code", "HISTORY_TEST_ERROR"}});
        return ready(Json{{"latest_index", 400}});
    }
    std::future<HistoryPage> fetch_page(std::optional<std::int64_t> upper, std::size_t count) override {
        const auto through = upper.value_or(400);
        if (fetch_error)
            throw ProtocolError(fetch_error, {{"code", "HISTORY_FETCH_ERROR"}});
        HistoryPage page;
        // 故意逆序返回并更换 UUID，验证 GUI 按索引排序和去重。
        for (auto index = through; index > std::max<std::int64_t>(0, through - static_cast<std::int64_t>(count));
             --index) {
            ChatMessageItem item;
            item.uuid = "history-" + std::to_string(index);
            item.chat_index = index;
            item.role = "assistant";
            item.text = text_bytes ? std::string(text_bytes, 'h') : "history";
            page.items.push_back(std::move(item));
        }
        page.has_more = through > static_cast<std::int64_t>(count);
        return ready(std::move(page));
    }
    std::future<std::vector<ChatMessageItem>> cached_history(std::int64_t before, std::size_t count) override {
        ++cached_calls;
        if (cached_error)
            throw ProtocolError(cached_error, {{"code", "HISTORY_CACHE_ERROR"}});
        return ready(fetch_page(before == 0 ? 400 : before - 1, count).get().items);
    }
    std::future<void> apply_committed_message(std::string, std::int64_t, ChatMessageItem) override {
        return done();
    }
    std::future<std::string> store_media(std::string, std::string, std::vector<std::byte>, std::string) override {
        return ready(std::string{});
    }
    std::future<std::string> get_media_path(std::string, std::string) override {
        return ready(std::string{});
    }
    std::future<std::string> fetch_media_if_needed(std::string, std::string) override {
        return ready(std::string{});
    }
    std::future<void> put_pending(PendingRequest) override {
        return done();
    }
    std::future<void> confirm_pending(std::string, Json) override {
        return done();
    }
    std::future<std::vector<PendingRequest>> list_pending() override {
        return ready(std::vector<PendingRequest>{});
    }
    std::future<void> remove_pending(std::string) override {
        return done();
    }
    std::future<MediaCacheStats> cache_stats() override {
        MediaCacheStats stats;
        stats.quota_mib = quota;
        return ready(stats);
    }
    std::future<void> set_cache_quota_mib(std::uint64_t value) override {
        quota = value;
        return done();
    }
    std::future<void> prune_cache(std::string) override {
        return done();
    }
};
class TestTransfer final : public IDataTransferService {
  public:
    std::string format;
    std::future<void> export_data(std::string, std::string value, std::string) override {
        format = std::move(value);
        if (format != "zip" && format != "markdown" && format != "txt")
            throw std::invalid_argument("invalid export format");
        return done();
    }
    std::future<ImportPreview> preview_import(std::string, std::string, std::string, std::vector<std::byte>) override {
        return ready(ImportPreview{});
    }
    std::future<Json> commit_import(std::string, std::string, bool, bool) override {
        return ready(Json::object());
    }
    std::future<void> download_backup(std::string, std::string) override {
        return done();
    }
    std::future<Json> reset_user_data() override {
        return ready(Json::object());
    }
};
class TestLocalUx final : public ILocalUxService {
    ServiceRegistry& services_;
    std::uint64_t& saved_;

  public:
    int writes{}, reads{}, prunes{};
    TestLocalUx(ServiceRegistry& services, std::uint64_t& saved) : services_(services), saved_(saved) {
    }
    std::future<void> save_draft(std::string, std::string, std::string) override {
        return done();
    }
    std::future<std::optional<LocalDraft>> load_draft(std::string) override {
        return ready(std::optional<LocalDraft>{});
    }
    std::future<void> clear_draft(std::string) override {
        return done();
    }
    std::future<void> set_reading_anchor(std::string, std::string) override {
        return done();
    }
    std::future<std::string> get_reading_anchor(std::string) override {
        return ready(std::string{});
    }
    std::future<std::vector<std::string>> list_quick_prompts() override {
        return ready(std::vector<std::string>{});
    }
    std::future<void> set_quick_prompts(std::vector<std::string>) override {
        return done();
    }
    std::future<MediaCacheStats> cache_stats() override {
        ++reads;
        auto sync = services_.find<ISyncService>();
        sync->set_cache_quota_mib(saved_).get();
        return sync->cache_stats();
    }
    std::future<void> set_cache_quota_mib(std::uint64_t value) override {
        ++writes;
        saved_ = value;
        return services_.find<ISyncService>()->set_cache_quota_mib(saved_);
    }
    std::future<void> prune_cache(std::string scope) override {
        ++prunes;
        return services_.find<ISyncService>()->prune_cache(std::move(scope));
    }
};
class UiShellIntegration : public ::testing::Test {
  protected:
    EventBus bus;
    ServiceRegistry services;
    ModuleManager manager{bus, services, AGENTLUO_TEST_MODULE_DIR, agentluo::validate_contracts_abi};
    test::KernelControlFixture control_host{manager, services};
    std::shared_ptr<ILive2DService> live;
    std::shared_ptr<IRenderOverlayHost> host;
    std::shared_ptr<IUiActionService> gui;
    void SetUp() override {
        ASSERT_TRUE(manager.load_module({"display_sdl2", {}, agentluo::encode_module_config(Json{{"headless_test", true}})})) << manager.last_error();
        ASSERT_TRUE(manager.load_module({"live2d"})) << manager.last_error();
        live = services.find<ILive2DService>();
        host = services.find<IRenderOverlayHost>();
        ASSERT_TRUE(live);
        ASSERT_TRUE(host);
        ASSERT_TRUE(manager.load_module({"ui_shell"})) << manager.last_error();
        gui = services.find<IUiActionService>();
        ASSERT_TRUE(gui);
    }
    void TearDown() override {
        manager.unload_all();
        gui.reset();
        host.reset();
        live.reset();
        manager.tick_all(0);
    }
    void tick(int count = 1) {
        for (int i = 0; i < count; ++i)
            manager.tick_all(1.0 / 60);
    }
    Json result(std::future<Json> future) {
        if (future.wait_for(2s) != std::future_status::ready) {
            ADD_FAILURE() << "UI action timed out";
            return Json::object();
        }
        return future.get();
    }
    void expect_error(std::future<Json> future) {
        ASSERT_EQ(future.wait_for(2s), std::future_status::ready);
        EXPECT_THROW(future.get(), std::runtime_error);
    }
    void expect_unmapped() {
        const auto path = (std::filesystem::path(AGENTLUO_TEST_MODULE_DIR) / "libmod_ui_shell.so").string();
        void* mapped = ::dlopen(path.c_str(), RTLD_NOW | RTLD_NOLOAD);
        EXPECT_EQ(mapped, nullptr) << "UI shell DSO still mapped";
        if (mapped)
            ::dlclose(mapped);
    }
};
TEST_F(UiShellIntegration, HeadlessMountsOverlayAndFilterWithoutDisplayOrSoftModules) {
    const auto modules = manager.list_modules();
    ASSERT_EQ(modules.size(), 3u);
    const auto found = std::find_if(modules.begin(), modules.end(), [](const auto& m) {
        return m.manifest.id == "ui_shell";
    });
    ASSERT_NE(found, modules.end());
    EXPECT_TRUE(found->manifest.requires_mods.empty());
    EXPECT_TRUE(found->manifest.optional_mods.empty());
    const auto& dependencies = found->manifest.service_dependencies;
    ASSERT_FALSE(dependencies.empty());
    EXPECT_EQ(dependencies.front().service_id, IRenderOverlayHost::kServiceId);
    EXPECT_TRUE(dependencies.front().required);
    EXPECT_EQ(host->native_sdl_window(), nullptr);
    EXPECT_EQ(host->native_gl_context(), nullptr);
    EXPECT_FALSE(manager.unload_module("display_sdl2")); // 仍强制要求宿主硬依赖。
    tick(60);
    auto state = gui->snapshot();
    EXPECT_TRUE(state["headless"].get<bool>());
    EXPECT_EQ(state["overlay_frames"], 60);
    EXPECT_EQ(live->status().rendered_frames, 60u);
    EXPECT_EQ(state["width"], 1024);
    EXPECT_EQ(state["height"], 768);
    EXPECT_EQ(state["panels"].size(), 5u);
    for (const auto& available : state["services"])
        EXPECT_FALSE(available.get<bool>());
    EXPECT_EQ(live->simulate_click(.5f, .3f), "头");
    EXPECT_EQ(gui->snapshot()["filter_events"], 1);
    auto collapse = gui->submit("gui.panel", {{"name", "chat"}, {"expanded", false}});
    tick();
    result(std::move(collapse));
    EXPECT_FALSE(gui->snapshot()["panels"]["chat"].get<bool>());
}
TEST_F(UiShellIntegration, MissingSoftDependenciesFailActionsWhileLive2DKeepsTicking) {
    const std::vector<std::string> actions{
        "auth.login",          "auth.auto_login", "auth.register",     "auth.reset",      "auth.accept",
        "chat.history",        "chat.connect",    "chat.send_text",    "chat.send_image", "audio.record",
        "chat.send_recording", "chat.test_voice", "call.capability",   "call.start",      "call.hangup",
        "call.inject_voice",   "dynamics.list",   "dynamics.comments", "dynamics.post",   "dynamics.reply",
        "dynamics.unread",     "dynamics.read"};
    for (const auto& action : actions) {
        auto request = gui->submit(action);
        tick(2);
        expect_error(std::move(request));
    }
    EXPECT_EQ(gui->snapshot()["failed"], actions.size());
    EXPECT_EQ(live->status().rendered_frames, actions.size() * 2);
    auto expression = gui->submit("live2d.expression", {{"name", "卖萌"}});
    auto transparency = gui->submit("live2d.transparent", {{"value", false}});
    tick();
    result(std::move(expression));
    result(std::move(transparency));
    EXPECT_EQ(live->status().expression_id, "moemoe");
    EXPECT_FALSE(live->status().transparent);
}
TEST_F(UiShellIntegration, EventsAreThreadSafeAndCommittedMessagesReplaceStreamingBubble) {
    std::thread producer([&] {
        bus.publish(AgentStateEvent{"listening"});
        bus.publish(ConnectionStateEvent{"chat", "ready", "connected"});
        bus.publish(DynamicsUnreadEvent{{true, 3, "post5"}});
        ChatMessageItem item;
        item.uuid = "same-uuid";
        item.role = "assistant";
        item.text = "stream";
        bus.publish(ChatMessageReceivedEvent{item, false});
        item.text = "committed";
        item.chat_index = 9;
        bus.publish(ChatMessageReceivedEvent{item, true});
    });
    producer.join();
    tick();
    const auto s = gui->snapshot();
    EXPECT_EQ(s["agent_state"].get<std::string>(), "listening");
    EXPECT_EQ(s["connection"]["chat"]["state"].get<std::string>(), "ready");
    EXPECT_TRUE(s["unread"].get<bool>());
    ASSERT_EQ(s["messages"].size(), 1u);
    EXPECT_EQ(s["messages"][0]["text"].get<std::string>(), "committed");
    EXPECT_EQ(s["messages"][0]["index"], 9);
    bus.publish(CacheResetEvent{"old", "new"});
    EXPECT_TRUE(gui->snapshot()["messages"].empty());
}
TEST_F(UiShellIntegration, AgreementGateFetchesDocumentAcceptsAndRetriesLoginAndRegistration) {
    auto auth = std::make_shared<TestAuth>();
    services.register_service<IAuthService>(auth);
    auto a = Json{{"server_url", "http://test"}, {"username", "tester"}, {"password", "pw"}, {"invite_code", "invite"}};
    EXPECT_TRUE(result(gui->submit("auth.login", a))["agreement_required"].get<bool>());
    EXPECT_EQ(auth->documents, 1);
    EXPECT_TRUE(gui->snapshot()["agreement_required"].get<bool>());
    EXPECT_EQ(result(gui->submit("auth.accept"))["user_id"].get<std::string>(), "tester");
    EXPECT_EQ(auth->logins, 2);
    EXPECT_EQ(auth->acceptance["credential"]["kind"].get<std::string>(), "password");
    EXPECT_FALSE(gui->snapshot()["agreement_required"].get<bool>());
    EXPECT_EQ(gui->snapshot().dump().find("secret-login"), std::string::npos);
    EXPECT_TRUE(result(gui->submit("auth.register", a))["agreement_required"].get<bool>());
    EXPECT_EQ(result(gui->submit("auth.accept"))["user_id"].get<std::string>(), "tester");
    EXPECT_EQ(auth->registrations, 2);
    EXPECT_EQ(auth->registration["agreement_version"].get<std::string>(), "v5");
    EXPECT_TRUE(auth->registration["accepted"].get<bool>());
    auth->accepted = false;
    EXPECT_TRUE(result(gui->submit("auth.auto_login", a))["agreement_required"].get<bool>());
    result(gui->submit("auth.accept"));
    EXPECT_EQ(auth->acceptance["credential"]["kind"].get<std::string>(), "auto_login");
    EXPECT_EQ(auth->auto_user, "tester");
    EXPECT_EQ(auth->auto_token, "secret-login");
    EXPECT_EQ(auth->acceptance["credential"]["token"].get<std::string>(), "secret-login");
    services.unregister_service<IAuthService>();
    tick();
    EXPECT_FALSE(gui->snapshot()["services"]["auth"].get<bool>());
}
TEST_F(UiShellIntegration, SoftServiceHotPlugAndSlowNetworkDoNotBlockRenderingOrGuiStop) {
    auto chat = std::make_shared<TestChat>();
    services.register_service<IChatService>(chat);
    EXPECT_TRUE(result(gui->submit("chat.send_text", {{"text", "hello"}}))["ok"].get<bool>());
    EXPECT_EQ(chat->last_text, "hello");
    services.unregister_service<IChatService>();
    expect_error(gui->submit("chat.send_text"));
    chat = std::make_shared<TestChat>();
    chat->delayed = std::make_shared<std::promise<Json>>();
    services.register_service<IChatService>(chat);
    auto pending = gui->submit("chat.send_text", {{"text", "delayed"}});
    const auto deadline = std::chrono::steady_clock::now() + 2s;
    while (chat->sends.load() == 0 && std::chrono::steady_clock::now() < deadline)
        std::this_thread::sleep_for(1ms);
    ASSERT_EQ(chat->sends.load(), 1);
    tick(120);
    EXPECT_EQ(pending.wait_for(0ms), std::future_status::timeout);
    EXPECT_EQ(live->status().rendered_frames, 120u);
    auto owner_pending = gui->submit("live2d.expression", {{"name", "呆呆脸"}});
    // 故意不完成网络 promise。GUI stop 会取消对其的等待。
    ASSERT_TRUE(manager.unload_module("ui_shell"));
    expect_error(std::move(pending));
    expect_error(std::move(owner_pending));
    const auto state = gui->snapshot();
    EXPECT_FALSE(state["running"].get<bool>());
    tick(60);
    live->simulate_click(.5f, .3f);
    bus.publish(AgentStateEvent{"after-stop"});
    EXPECT_EQ(gui->snapshot()["overlay_frames"], state["overlay_frames"]);
    EXPECT_EQ(gui->snapshot()["filter_events"], state["filter_events"]);
    EXPECT_EQ(gui->snapshot()["agent_state"], state["agent_state"]);
    EXPECT_EQ(live->status().rendered_frames, 180u);
    services.unregister_service<IChatService>();
}
TEST_F(UiShellIntegration, PostedSelfUnloadRemovesCallbacksAndDsoAndAllowsRepeatedReload) {
    for (int round = 0; round < 3; ++round) {
        std::vector<std::string> lifecycle;
        auto sub = bus.subscribe<ModuleLifecycleEvent>([&](const auto& e) {
            if (e.module_id == "ui_shell")
                lifecycle.push_back(e.state);
        });
        tick(3);
        live->set_transparent_background(false);
        auto request = gui->submit("gui.unload");
        // 再将一个动作入队，证明过期的已投递闭包无法使用停止后的 shell。
        auto stale = gui->submit("live2d.expression", {{"name", "呆呆脸"}});
        EXPECT_TRUE(services.find<IUiActionService>());
        EXPECT_EQ(request.wait_for(0ms), std::future_status::timeout);
        tick();
        EXPECT_TRUE(result(std::move(request))["unloaded"].get<bool>());
        expect_error(std::move(stale));
        EXPECT_EQ(lifecycle, (std::vector<std::string>{"stopped", "shutdown", "destroyed", "unloaded"}));
        EXPECT_FALSE(services.find<IUiActionService>());
        ASSERT_EQ(manager.list_modules().size(), 2u);
        EXPECT_TRUE(live->status().transparent);
        const auto frames = live->status().rendered_frames;
        const auto old = gui->snapshot();
        tick(10);
        EXPECT_EQ(live->status().rendered_frames, frames + 10);
        EXPECT_EQ(live->simulate_click(.5f, .3f), "头");
        EXPECT_EQ(gui->snapshot()["filter_events"], old["filter_events"]);
        expect_error(gui->submit("chat.send_text"));
        gui.reset();
        manager.tick_all(0);
        expect_unmapped();
        ASSERT_TRUE(manager.load_module({"ui_shell"})) << manager.last_error();
        gui = services.find<IUiActionService>();
        ASSERT_TRUE(gui);
        EXPECT_EQ(gui->snapshot()["overlay_frames"], 0);
        tick();
        EXPECT_EQ(gui->snapshot()["overlay_frames"], 1);
    }
}
TEST_F(UiShellIntegration, ConsolePostsModuleOperationsAndProtectsRenderHost) {
    struct Probe final : IModule {
        Json* observed;
        explicit Probe(Json* out) : observed(out) {
        }
        ModuleManifest manifest() const override {
            return ModuleManifest{"probe"};
        }
        void init(ModuleContext& ctx) override {
            *observed = agentluo::module_config(ctx);
        }
        void start() override {
        }
        void stop() override {
        }
        void shutdown() override {
        }
    };
    Json observed;
    manager.register_factory("probe", [&] {
        return new Probe(&observed);
    });
    auto load = gui->submit("module.load", {{"id", "probe"}, {"config", {{"mode", "test"}}}});
    tick();
    result(std::move(load));
    EXPECT_EQ(observed["mode"].get<std::string>(), "test");
    auto unload = gui->submit("module.unload", {{"id", "probe"}});
    tick();
    result(std::move(unload));
    observed = nullptr;
    auto reload = gui->submit("module.load", {{"id", "probe"}});
    tick();
    result(std::move(reload));
    EXPECT_EQ(observed["mode"].get<std::string>(), "test");
    for (const auto* id : {"display_sdl2", "ui_shell", "kernel", "host"}) {
        auto request = gui->submit("module.unload", {{"id", id}});
        tick();
        expect_error(std::move(request));
    }
    ASSERT_TRUE(manager.unload_module("probe")); // 在 observed 的生命周期结束前
}
TEST_F(UiShellIntegration, SoftDependencyReloadReportsSuccessAndCancelsUnexecutedOwnerJob) {
    auto previous = gui;
    auto reload = gui->submit("module.reload", {{"id", "live2d"}});
    auto stale = gui->submit("live2d.expression", {{"name", "呆呆脸"}});
    tick();
    EXPECT_TRUE(result(std::move(reload)).at("ok").get<bool>());
    expect_error(std::move(stale));
    EXPECT_FALSE(previous->snapshot().at("running").get<bool>());
    gui = services.find<IUiActionService>();
    live = services.find<ILive2DService>();
    ASSERT_TRUE(gui);
    ASSERT_TRUE(live);
    EXPECT_FALSE(gui == previous);
    EXPECT_TRUE(gui->snapshot().at("running").get<bool>());
}
TEST_F(UiShellIntegration, ProfileReloadKeepsEffectiveHostConfiguration) {
    struct Probe final : IModule {
        Json& observed;
        explicit Probe(Json& value) : observed(value) {
        }
        ModuleManifest manifest() const override {
            return ModuleManifest{"profile_probe"};
        }
        void init(ModuleContext& context) override {
            observed = agentluo::module_config(context);
        }
        void start() override {
        }
        void stop() override {
        }
        void shutdown() override {
        }
    };
    Json observed;
    manager.register_factory("profile_probe", [&] {
        return new Probe(observed);
    });
    const Json raw{{"data_dir", "raw-data"}, {"server_url", "http://profile"}, {"mode", "profile"}};
    const Json effective{{"data_dir", "host-data"},
                         {"cache_dir", "host-cache"},
                         {"ca_file", "host-ca"},
                         {"server_url", "https://override"},
                         {"mode", "profile"}};
    const Json profile{{"modules", Json::array({{{"id", "profile_probe"}, {"enabled", false}, {"config", raw}}})}};
    ASSERT_TRUE(manager.unload_module("ui_shell"));
    gui.reset();
    ASSERT_TRUE(manager.load_modules(agentluo::parse_module_specs(profile)));
    ASSERT_TRUE(manager.load_module({"ui_shell"})) << manager.last_error();
    gui = services.find<IUiActionService>();
    ASSERT_TRUE(gui);
    auto load = gui->submit("module.load", {{"id", "profile_probe"}});
    tick();
    result(std::move(load));
    EXPECT_EQ(observed, raw);
    ASSERT_TRUE(manager.reload_module("profile_probe", agentluo::encode_module_config(effective)));
    auto reload = gui->submit("module.reload", {{"id", "profile_probe"}});
    tick();
    EXPECT_TRUE(result(std::move(reload)).at("ok").get<bool>());
    EXPECT_EQ(observed, effective);
    auto override = gui->submit("module.reload", {{"id", "profile_probe"}, {"config", {{"mode", "explicit"}}}});
    tick();
    result(std::move(override));
    EXPECT_EQ(observed, Json({{"mode", "explicit"}}));
    ASSERT_TRUE(manager.unload_module("profile_probe"));
}
TEST_F(UiShellIntegration, CompletedSelfUnloadFutureRetainsDsoUntilLastReferenceIsReleased) {
    auto completed = gui->submit("gui.unload").share();
    tick();
    ASSERT_EQ(completed.wait_for(0ms), std::future_status::ready);
    EXPECT_TRUE(completed.get().at("unloaded").get<bool>());
    EXPECT_FALSE(gui->snapshot().at("running").get<bool>());
    gui.reset();
    tick();
    const auto path = (std::filesystem::path(AGENTLUO_TEST_MODULE_DIR) / "libmod_ui_shell.so").string();
    void* mapped = ::dlopen(path.c_str(), RTLD_NOW | RTLD_NOLOAD);
    EXPECT_NE(mapped, nullptr);
    if (mapped)
        ::dlclose(mapped);
    completed = {};
    tick();
    expect_unmapped();
}
TEST_F(UiShellIntegration, MissingControlServiceKeepsRenderingAndLocalOwnerActionsAvailable) {
    control_host.provider.shutdown();
    ASSERT_TRUE(manager.unload_module("ui_shell"));
    gui.reset();
    ASSERT_TRUE(manager.load_module({"ui_shell"})) << manager.last_error();
    gui = services.find<IUiActionService>();
    ASSERT_TRUE(gui);
    tick(2);
    EXPECT_EQ(gui->snapshot().at("overlay_frames"), 2);
    auto panel = gui->submit("gui.panel", {{"name", "chat"}, {"expanded", false}});
    tick();
    EXPECT_TRUE(result(std::move(panel)).at("ok").get<bool>());
    EXPECT_FALSE(gui->snapshot().at("panels").at("chat").get<bool>());
    expect_error(gui->submit("module.load", {{"id", "probe"}}));
    expect_error(gui->submit("gui.unload"));
    EXPECT_TRUE(gui->snapshot().at("running").get<bool>());
}
TEST_F(UiShellIntegration, QueuedControlFailsOnUiStopAndProviderShutdown) {
    auto pending = gui->submit("module.reload", {{"id", "live2d"}});
    ASSERT_TRUE(manager.unload_module("ui_shell"));
    expect_error(std::move(pending));
    tick();
    ASSERT_TRUE(manager.load_module({"ui_shell"}));
    gui = services.find<IUiActionService>();
    auto queued = gui->submit("module.reload", {{"id", "live2d"}});
    control_host.provider.shutdown();
    expect_error(std::move(queued));
    EXPECT_TRUE(gui->snapshot().at("running").get<bool>());
}
TEST_F(UiShellIntegration, RestrictedMetadataAndControlErrorsDoNotExposeConfigurationSecrets) {
    struct SecretProbe final : IModule {
        ModuleManifest manifest() const override { return ModuleManifest{"secret_probe"}; }
        void init(ModuleContext&) override { throw std::runtime_error("private-token-secret"); }
        void start() override {}
        void stop() override {}
        void shutdown() override {}
    };
    manager.register_factory("secret_probe", [] { return new SecretProbe; });
    auto request = gui->submit("module.load", {{"id", "secret_probe"},
                                              {"config", {{"token", "private-token-secret"}}}});
    tick();
    ASSERT_EQ(request.wait_for(0ms), std::future_status::ready);
    try {
        request.get();
        FAIL() << "secret probe must fail";
    } catch (const std::runtime_error& error) {
        EXPECT_EQ(std::string(error.what()).find("private-token-secret"), std::string::npos);
    }
    tick(2);
    EXPECT_EQ(gui->snapshot().dump().find("private-token-secret"), std::string::npos);
    const auto metadata_snapshot = gui->snapshot();
    for (const auto& item : metadata_snapshot.at("modules")) {
        EXPECT_FALSE(item.contains("config"));
        EXPECT_TRUE(item.contains("render_host"));
    }
    {
        ResourceScope unauthorized({"untrusted_ui_plugin", {}});
        EXPECT_EQ(control_host.service->unload("live2d").get().code, KernelControlCode::Denied);
    }
}
TEST_F(UiShellIntegration, RealUiSwapSyncRestartsUiAndPreservesHostCandidateConfiguration) {
    class SyncProvider final : public IModule {
        std::string id_;
        std::map<std::string, Json>& observed_;
        ModuleContext* context_{};
      public:
        SyncProvider(std::string id, std::map<std::string, Json>& observed)
            : id_(std::move(id)), observed_(observed) {}
        ModuleManifest manifest() const override {
            ModuleManifest value{id_};
            value.provides_services = {{ISyncService::kServiceId, 1}};
            return value;
        }
        void init(ModuleContext& context) override {
            context_ = &context;
            observed_[id_] = agentluo::module_config(context);
        }
        void start() override {
            context_->services().register_service<ISyncService>(std::make_shared<TestSync>());
        }
        void stop() override { context_->services().unregister_service<ISyncService>(); }
        void shutdown() override { context_ = nullptr; }
    };
    auto observed = std::make_shared<std::map<std::string, Json>>();
    for (const auto* id : {"sync_sqlite", "sync_memory"})
        manager.register_factory(id, [name = std::string(id), observed] {
            return new SyncProvider(name, *observed);
        });
    const Json sqlite{{"cache_dir", "host-sqlite"}, {"token", "private-sqlite-secret"}};
    const Json memory{{"cache_dir", "host-memory"}, {"token", "private-memory-secret"}};
    ASSERT_TRUE(manager.load_modules(agentluo::parse_module_specs({{"modules", Json::array({
        {{"id", "sync_sqlite"}, {"config", sqlite}},
        {{"id", "sync_memory"}, {"enabled", false}, {"config", memory}}
    })}})));
    for (const auto* target : {"sync_memory", "sync_sqlite"}) {
        tick(2);
        auto previous = gui;
        auto swap = gui->submit("module.swap_sync");
        auto stale = gui->submit("live2d.expression", {{"name", "???"}});
        tick();
        EXPECT_TRUE(result(std::move(swap)).at("ok").get<bool>());
        expect_error(std::move(stale));
        EXPECT_FALSE(previous->snapshot().at("running").get<bool>());
        gui = services.find<IUiActionService>();
        ASSERT_TRUE(gui);
        EXPECT_NE(gui, previous);
        EXPECT_TRUE(gui->snapshot().at("running").get<bool>());
        const auto call_field = gui->snapshot().at("services");
        EXPECT_TRUE(call_field.contains("call"));
        EXPECT_EQ(observed->at(target), std::string(target) == "sync_memory" ? memory : sqlite);
        EXPECT_EQ(gui->snapshot().dump().find("private-"), std::string::npos);
        const auto modules = manager.list_modules();
        EXPECT_TRUE(std::any_of(modules.begin(), modules.end(), [&](const auto& item) {
            return item.manifest.id == target;
        }));
        EXPECT_EQ(Json::parse(manager.module_configuration("sync_memory")->config.payload), memory);
        EXPECT_EQ(Json::parse(manager.module_configuration("sync_sqlite")->config.payload), sqlite);
    }
    auto unload = gui->submit("gui.unload");
    tick();
    EXPECT_TRUE(result(std::move(unload)).at("unloaded").get<bool>());
    gui.reset();
    tick();
    expect_unmapped();
    manager.unload_all(); // Release probes before the observed configuration storage.
}
TEST_F(UiShellIntegration, HistoryPagesMergeByIndexAndSlideOldWindowAtTwoHundred) {
    auto sync = std::make_shared<TestSync>();
    services.register_service<ISyncService>(sync);
    for (int index = 201; index <= 400; ++index) {
        ChatMessageItem item;
        item.uuid = "event-" + std::to_string(index);
        item.chat_index = index;
        bus.publish(ChatMessageReceivedEvent{item});
    }
    result(gui->submit("chat.history", {{"through_index", 200}}));
    auto messages = gui->snapshot().at("messages");
    ASSERT_EQ(messages.size(), 200u);
    for (int index = 0; index < 200; ++index)
        EXPECT_EQ(messages.at(index).at("index"), index + 151);
    result(gui->submit("chat.history", {{"through_index", 200}}));
    EXPECT_EQ(gui->snapshot().at("messages"), messages);
    result(gui->submit("chat.history", {{"through_index", 400}}));
    messages = gui->snapshot().at("messages");
    ASSERT_EQ(messages.size(), 200u);
    for (int index = 0; index < 200; ++index)
        EXPECT_EQ(messages.at(index).at("index"), index + 201);
    result(gui->submit("chat.history"));
    EXPECT_EQ(gui->snapshot().at("messages"), messages);
    services.unregister_service<ISyncService>();
}
TEST_F(UiShellIntegration, HistoryActionReadsOfflineCacheWithoutHidingAuthenticationOrProtocolErrors) {
    auto sync = std::make_shared<TestSync>();
    services.register_service<ISyncService>(sync);
    sync->error = -1;
    const auto page = result(gui->submit("chat.history", {{"local_only", true}}));
    EXPECT_TRUE(page.at("offline").get<bool>());
    ASSERT_EQ(page.at("items").size(), 50u);
    EXPECT_EQ(page.at("items").front().at("index"), 351);
    EXPECT_EQ(gui->snapshot().at("messages").back().at("index"), 400);
    EXPECT_EQ(sync->cached_calls, 1);
    const auto older = result(gui->submit("chat.history", {{"through_index", 350}, {"local_only", true}}));
    EXPECT_EQ(older.at("items").front().at("index"), 301);
    for (const auto code : {401, 403, 409, 500}) {
        const auto before = sync->cached_calls;
        sync->error = code;
        expect_error(gui->submit("chat.history"));
        EXPECT_EQ(sync->cached_calls, before);
        EXPECT_FALSE(gui->snapshot().at("last_error").get<std::string>().find("HTTP " + std::to_string(code)) ==
                     std::string::npos);
    }
    sync->error = 0;
    for (const auto code : {401, 403, 409}) {
        sync->fetch_error = code;
        const auto before = sync->cached_calls;
        expect_error(gui->submit("chat.history"));
        EXPECT_EQ(sync->cached_calls, before);
        sync->fetch_error = 0;
        sync->cached_error = code;
        expect_error(gui->submit("chat.history", {{"local_only", true}}));
        EXPECT_FALSE(gui->snapshot().at("last_error").get<std::string>().find("HTTP " + std::to_string(code)) ==
                     std::string::npos);
        sync->cached_error = 0;
    }
    services.unregister_service<ISyncService>();
}
TEST_F(UiShellIntegration, HistoryWindowPreservesFailedLocalMessageAndDeduplicatesCommittedIndex) {
    auto sync = std::make_shared<TestSync>();
    services.register_service<ISyncService>(sync);
    for (int index = 201; index <= 400; ++index) {
        ChatMessageItem item;
        item.uuid = "event-" + std::to_string(index);
        item.chat_index = index;
        bus.publish(ChatMessageReceivedEvent{item});
    }
    ChatMessageItem failed;
    failed.uuid = failed.client_msg_id = "local-pending";
    failed.delivery_state = "failed";
    failed.data = {{"error", "offline"}};
    bus.publish(ChatMessageReceivedEvent{failed});
    result(gui->submit("chat.history", {{"through_index", 200}}));
    const auto snapshot = gui->snapshot();
    const auto& messages = snapshot.at("messages");
    ASSERT_EQ(messages.size(), 200u);
    EXPECT_EQ(messages.front().at("index"), 151);
    // 本地消息入窗时已淘汰 201；分页合并不能捏造未返回的记录。
    EXPECT_EQ(messages.at(50).at("index"), 202);
    EXPECT_EQ(messages.at(198).at("index"), 350);
    EXPECT_EQ(messages.back().at("uuid"), "local-pending");
    EXPECT_EQ(messages.back().at("state"), "failed");
    EXPECT_EQ(messages.back().at("error"), "offline");
    result(gui->submit("chat.history", {{"through_index", 200}}));
    EXPECT_EQ(gui->snapshot().at("messages"), messages);
    services.unregister_service<ISyncService>();
}
TEST_F(UiShellIntegration, NearWireLimitMessagesEvictOldBodiesWithinCumulativeBudget) {
    ChatMessageItem item;
    item.role = "assistant";
    item.type = "text";
    item.text.assign(256 * 1024 - 1024, 'x');
    for (int index = 1; index <= 24; ++index) {
        item.uuid = "large-" + std::to_string(index);
        item.chat_index = index;
        bus.publish(ChatMessageReceivedEvent{item, true});
        const auto snapshot = gui->snapshot();
        EXPECT_LE(snapshot.at("chat_memory").at("bytes").get<std::size_t>(), ui_shell::ChatWindow::kMaxBytes);
        EXPECT_EQ(snapshot.at("messages").back().at("index").get<int>(), index);
    }
    const auto snapshot = gui->snapshot();
    ASSERT_FALSE(snapshot.at("messages").empty());
    EXPECT_GT(snapshot.at("messages").front().at("index").get<int>(), 1);
    EXPECT_LT(snapshot.at("messages").size(), 24u);
    EXPECT_TRUE(snapshot.at("messages").back().at("text_truncated").get<bool>());
    EXPECT_EQ(snapshot.at("failed").get<int>(), 0);

    const auto before = snapshot.at("chat_memory").at("bytes").get<std::size_t>();
    item.text = "replacement";
    bus.publish(ChatMessageReceivedEvent{item, true});
    EXPECT_LT(gui->snapshot().at("chat_memory").at("bytes").get<std::size_t>(), before);
    bus.publish(CacheResetEvent{});
    EXPECT_EQ(gui->snapshot().at("chat_memory").at("bytes").get<std::size_t>(), 0u);
}
TEST_F(UiShellIntegration, SnapshotProjectsLongTextWithoutAllocatingAnotherFullBody) {
    ChatMessageItem item;
    item.uuid = "allocation-probe";
    item.role = "assistant";
    item.text.assign(256 * 1024 - 1024, 'a');
    bus.publish(ChatMessageReceivedEvent{item, true});
    std::size_t largest = 0;
    struct Probe {
        explicit Probe(std::size_t& value) {
            ui_action_allocation_probe::largest = &value;
        }
        ~Probe() {
            ui_action_allocation_probe::largest = nullptr;
        }
    };
    Json snapshot;
    {
        Probe probe(largest);
        snapshot = gui->snapshot();
    }
    // 原来的 value_ 整体拷贝会分配约 255 KiB 的正文字符串。
    EXPECT_LT(largest, 64 * 1024u);
    const auto& message = snapshot.at("messages").at(0);
    EXPECT_LE(message.at("text").get_ref<const std::string&>().size(), ui_shell::ChatWindow::kPreviewBytes);
    EXPECT_EQ(message.at("text_bytes").get<std::size_t>(), item.text.size());
    EXPECT_TRUE(message.at("text_truncated").get<bool>());
    EXPECT_GT(snapshot.at("chat_memory").at("bytes").get<std::size_t>(), 250 * 1024u);
}
TEST_F(UiShellIntegration, LongHistoryStoresOnlyCursorsAndKeepsRequestedWindowDirection) {
    auto sync = std::make_shared<TestSync>();
    sync->text_bytes = 256 * 1024 - 1024;
    services.register_service<ISyncService>(sync);
    const auto first_page = result(gui->submit("chat.history"));
    EXPECT_EQ(first_page.at("items").size(), 50u);
    EXPECT_FALSE(first_page.at("items").front().contains("text"));
    auto snapshot = gui->snapshot();
    EXPECT_EQ(snapshot.at("messages").back().at("index").get<int>(), 400);
    EXPECT_FALSE(snapshot.at("history").at("items").back().contains("text"));
    EXPECT_LE(snapshot.at("chat_memory").at("bytes").get<std::size_t>(), ui_shell::ChatWindow::kMaxBytes);
    result(gui->submit("chat.history", {{"through_index", 300}}));
    snapshot = gui->snapshot();
    EXPECT_EQ(snapshot.at("messages").front().at("index").get<int>(), 251);
    EXPECT_EQ(snapshot.at("history").at("items").front().at("index").get<int>(), 251);
    services.unregister_service<ISyncService>();
}
TEST_F(UiShellIntegration, BytePressurePreservesFailedLocalTextAndItsRetryId) {
    auto chat = std::make_shared<TestChat>();
    services.register_service<IChatService>(chat);
    ChatMessageItem local;
    local.uuid = local.client_msg_id = "retry-retained";
    local.role = "user";
    local.type = "text";
    local.text.assign(12 * 1024, 'r');
    local.delivery_state = "failed";
    local.data = {{"error", "offline"}};
    bus.publish(ChatMessageReceivedEvent{local});
    for (int index = 1; index <= 12; ++index) {
        ChatMessageItem remote;
        remote.uuid = "remote-" + std::to_string(index);
        remote.role = "assistant";
        remote.chat_index = index;
        remote.text.assign(256 * 1024 - 1024, 'x');
        bus.publish(ChatMessageReceivedEvent{std::move(remote), true});
    }
    const auto snapshot = gui->snapshot();
    ASSERT_EQ(snapshot.at("messages").back().at("uuid").get<std::string>(), local.uuid);
    EXPECT_EQ(snapshot.at("messages").back().at("state").get<std::string>(), "failed");
    EXPECT_EQ(snapshot.at("messages").back().at("text").get<std::string>(), local.text);
    EXPECT_TRUE(result(gui->submit("chat.send_text", {{"text", local.text}, {"retry_of", local.uuid}}))
                    .at("ok").get<bool>());
    EXPECT_EQ(chat->last_text, local.text);
    EXPECT_EQ(gui->snapshot().at("messages").back().at("client_msg_id").get<std::string>(), local.client_msg_id);
    services.unregister_service<IChatService>();
}
TEST_F(UiShellIntegration, OversizedRetainedInputReportsFailureWithoutLosingExistingRow) {
    ChatMessageItem item;
    item.uuid = "kept";
    item.text = "small";
    bus.publish(ChatMessageReceivedEvent{item});
    item.uuid = "rejected";
    item.text.reserve(ui_shell::ChatWindow::kMaxTextBytes + 1);
    bus.publish(ChatMessageReceivedEvent{std::move(item)});
    const auto snapshot = gui->snapshot();
    ASSERT_EQ(snapshot.at("messages").size(), 1u);
    EXPECT_EQ(snapshot.at("messages").front().at("uuid").get<std::string>(), "kept");
    EXPECT_EQ(snapshot.at("failed").get<int>(), 1);
    EXPECT_EQ(snapshot.at("last_action").get<std::string>(), "chat.receive");
    EXPECT_FALSE(snapshot.at("last_error").get<std::string>().empty());
}
TEST(ChatWindowBudget, ReplacementsDeduplicationAndClearReleaseLeases) {
    ui_shell::ChatWindow window;
    ChatMessageItem local;
    local.uuid = local.client_msg_id = "local";
    local.role = "user";
    local.type = "text";
    local.delivery_state = "failed";
    local.text.assign(12 * 1024, 'l');
    window.merge(local);
    EXPECT_EQ(window.retry("local", local.text), "local");
    ChatMessageItem server = local;
    server.uuid = "server";
    server.client_msg_id.clear();
    server.chat_index = 9;
    server.delivery_state.clear();
    window.merge(server);
    ASSERT_EQ(window.size(), 2u);
    const auto duplicate_bytes = window.bytes();
    server.client_msg_id = "local";
    window.merge(server);
    EXPECT_EQ(window.size(), 1u);
    EXPECT_LT(window.bytes(), duplicate_bytes);
    window.complete("local", "failed", "late failure");
    EXPECT_EQ(window.snapshot().front().at("state").get<std::string>(), "sent");
    server.text = "short";
    const auto before = window.bytes();
    window.merge(server);
    EXPECT_LT(window.bytes(), before);
    window.clear();
    EXPECT_EQ(window.bytes(), 0u);
}
TEST(ChatWindowBudget, SaturatedPendingRowsRejectNewWorkAndKeepRetryAndFailureFeedback) {
    ui_shell::ChatWindow window;
    ChatMessageItem item;
    item.role = "user";
    item.type = "text";
    item.delivery_state = "sending";
    item.text.assign(16 * 1024, 'p');
    bool rejected = false;
    for (int index = 0; index < 200; ++index) {
        item.uuid = item.client_msg_id = "pending-" + std::to_string(index);
        try {
            window.merge(item);
        } catch (const std::length_error&) {
            rejected = true;
            break;
        }
    }
    ASSERT_TRUE(rejected);
    const auto count = window.size();
    EXPECT_LE(window.bytes(), ui_shell::ChatWindow::kMaxBytes);
    window.complete("pending-0", "failed", std::string(1024, 'e'));
    EXPECT_EQ(window.retry("pending-0", item.text), "pending-0");
    EXPECT_EQ(window.size(), count);
    EXPECT_LE(window.bytes(), ui_shell::ChatWindow::kMaxBytes);
    window.clear();
    EXPECT_EQ(window.bytes(), 0u);
}
TEST(ChatWindowBudget, Utf8PreviewAndFullPendingSnapshotRemainWithinBudget) {
    ui_shell::ChatWindow window;
    ChatMessageItem item;
    item.uuid = "utf8";
    item.role = "assistant";
    for (int i = 0; i < 5000; ++i)
        item.text += "消息";
    window.merge(item);
    auto snapshot = window.snapshot();
    EXPECT_NO_THROW(snapshot.dump());
    EXPECT_TRUE(snapshot.front().at("text_truncated").get<bool>());
    EXPECT_LE(ui_shell::json_memory_cost(snapshot, ui_shell::ChatWindow::kMaxBytes,
                                        ui_shell::ChatWindow::kMaxTextBytes), ui_shell::ChatWindow::kMaxBytes);
    window.clear();
    item.uuid = item.client_msg_id = "pending";
    item.role = "user";
    item.delivery_state = "sending";
    item.text = std::string(12 * 1024, 'p');
    window.merge(item);
    snapshot = window.snapshot();
    EXPECT_EQ(snapshot.front().at("text").get<std::string>(), item.text);
    EXPECT_FALSE(snapshot.front().contains("text_truncated"));
    item.uuid = item.client_msg_id = "oversized-pending";
    item.text = std::string(ui_shell::ChatWindow::kMaxPendingTextBytes + 1, 'x');
    EXPECT_THROW(window.merge(item), std::length_error);
    EXPECT_EQ(window.size(), 1u);
}
TEST(ChatWindowBudget, FailedMediaCanBeEvictedAndLateFailureCannotRevokeCommit) {
    ui_shell::ChatWindow window;
    ChatMessageItem item;
    item.role = "user";
    item.type = "image";
    item.delivery_state = "failed";
    for (int i = 0; i < 220; ++i) {
        item.uuid = item.client_msg_id = "failed-image-" + std::to_string(i);
        EXPECT_NO_THROW(window.merge(item));
    }
    EXPECT_LE(window.size(), ui_shell::ChatWindow::kMaxMessages);
    EXPECT_LE(window.bytes(), ui_shell::ChatWindow::kMaxBytes);
    item.uuid = "server";
    item.client_msg_id = "committed-client";
    item.chat_index = 9;
    item.delivery_state.clear();
    window.clear();
    window.merge(item);
    window.complete("committed-client", "failed", "late failure");
    EXPECT_EQ(window.snapshot().front().at("state").get<std::string>(), "");
    EXPECT_FALSE(window.snapshot().front().contains("error"));
}
TEST(UiActionActionBridge, BoundedPendingResultsAreConsumedAndCapacityRecovers) {
    std::vector<std::shared_ptr<std::promise<Json>>> promises;
    std::vector<std::weak_ptr<int>> tokens;
    int rejections = 0;
    ui_shell::UiActionBridge submissions(
        [&](const std::string&, const Json&) {
            auto promise = std::make_shared<std::promise<Json>>();
            promises.push_back(promise);
            return promise->get_future();
        },
        [&](const std::string& action, const std::string&) {
            EXPECT_EQ(action, "chat.history");
            ++rejections;
        });
    for (int i = 0; i < 64; ++i)
        submissions.submit("chat.history", Json::object());
    EXPECT_EQ(promises.size(), 64u);
    submissions.submit("chat.history", Json::object());
    EXPECT_EQ(rejections, 1);
    EXPECT_EQ(promises.size(), 64u);
    // 异常对象的存活期证明 bridge 真正 get 并销毁 future，而非忽略异步失败。
    struct Failure : std::runtime_error {
        std::shared_ptr<int> token;
        explicit Failure(std::shared_ptr<int> token) : std::runtime_error("test failure"), token(std::move(token)) {
        }
    };
    for (auto& promise : promises) {
        auto token = std::make_shared<int>(1);
        tokens.push_back(token);
        promise->set_exception(std::make_exception_ptr(Failure(std::move(token))));
    }
    promises.clear();
    submissions.collect();
    for (const auto& token : tokens)
        EXPECT_TRUE(token.expired());
    submissions.submit("chat.history", Json::object());
    ASSERT_EQ(promises.size(), 1u);
    EXPECT_EQ(rejections, 1);
    promises.front()->set_value(Json::object());
    submissions.collect();
}
TEST_F(UiShellIntegration, BuiltinBridgeShowsActionBudgetRejectionInUiSnapshot) {
    auto chat = std::make_shared<TestChat>();
    chat->delayed = std::make_shared<std::promise<Json>>();
    auto sync = std::make_shared<TestSync>();
    services.register_service<IChatService>(chat);
    services.register_service<ISyncService>(sync);
    auto blocked = gui->submit("chat.send_text", {{"text", "block worker"}});
    const auto deadline = std::chrono::steady_clock::now() + 2s;
    while (!chat->sends.load() && std::chrono::steady_clock::now() < deadline)
        std::this_thread::yield();
    ASSERT_EQ(chat->sends.load(), 1);
    std::vector<std::future<Json>> queued;
    const Json padding{{"padding", std::string(12 * 1024, 'q')}};
    bool rejected = false;
    for (int i = 0; i < 32; ++i) {
        auto future = gui->submit("chat.connect", padding);
        if (future.wait_for(0ms) == std::future_status::ready) {
            EXPECT_THROW(future.get(), std::runtime_error);
            rejected = true;
            break;
        }
        queued.push_back(std::move(future));
    }
    ASSERT_TRUE(rejected);
    ASSERT_LT(queued.size(), 32u); // 字节预算先于条数队列上限生效。
    // 用最小动作耗尽最后的零碎额度，保证 chat.history 的小载荷也被拒绝。
    rejected = false;
    for (int i = 0; i < 32; ++i) {
        auto future = gui->submit("chat.connect");
        if (future.wait_for(0ms) == std::future_status::ready) {
            EXPECT_THROW(future.get(), std::runtime_error);
            rejected = true;
            break;
        }
        queued.push_back(std::move(future));
    }
    ASSERT_TRUE(rejected);
    ASSERT_LT(queued.size(), 32u);
    const auto before = gui->snapshot().at("failed").get<std::uint64_t>();
    // 生产 make_bridge 使用同一个适配器；直接提交不依赖 ImGui 激活或窗口。
    ui_shell::UiActionBridge submissions(
        [&](const std::string& action, const Json& payload) { return gui->submit(action, payload); },
        [](const std::string&, const std::string&) { ADD_FAILURE() << "unexpected bridge result limit"; });
    ui_shell::builtin::UiAppBridge bridge;
    bridge.submit = [&](const std::string& action, const Json& payload) { submissions.submit(action, payload); };
    bridge.submit("chat.history", {{"local_only", true}});
    const auto snapshot = gui->snapshot();
    EXPECT_EQ(snapshot.at("failed").get<std::uint64_t>(), before + 1);
    EXPECT_EQ(snapshot.at("last_action").get<std::string>(), "chat.history");
    EXPECT_FALSE(snapshot.at("last_error").get<std::string>().empty());
    EXPECT_NE(snapshot.at("last_error").get<std::string>().find("byte budget"), std::string::npos);
    chat->delayed->set_value({{"ok", true}});
    result(std::move(blocked));
    for (auto& future : queued)
        result(std::move(future));
    services.unregister_service<ISyncService>();
    services.unregister_service<IChatService>();
}
TEST_F(UiShellIntegration, ExportActionDefaultsToBackendZipFormat) {
    auto transfer = std::make_shared<TestTransfer>();
    services.register_service<IDataTransferService>(transfer);
    EXPECT_TRUE(result(gui->submit("data.export")).at("ok").get<bool>());
    EXPECT_EQ(transfer->format, "zip");
    services.unregister_service<IDataTransferService>();
}
TEST_F(UiShellIntegration, CacheActionsUsePersistentAuthorityAndReapplyQuotaAfterProviderReplacement) {
    std::uint64_t saved = 512;
    auto sync = std::make_shared<TestSync>();
    auto local = std::make_shared<TestLocalUx>(services, saved);
    services.register_service<ISyncService>(sync);
    services.register_service<ILocalUxService>(local);
    EXPECT_EQ(result(gui->submit("cache.quota", {{"mib", "64"}})).at("quota_mib"), 64);
    EXPECT_EQ(local->writes, 1);
    EXPECT_EQ(saved, 64u);
    services.unregister_service<ISyncService>();
    services.unregister_service<ILocalUxService>();
    sync = std::make_shared<TestSync>();
    local = std::make_shared<TestLocalUx>(services, saved);
    services.register_service<ISyncService>(sync);
    services.register_service<ILocalUxService>(local);
    EXPECT_EQ(result(gui->submit("cache.stats")).at("quota_mib"), 64);
    EXPECT_EQ(local->reads, 1);
    EXPECT_EQ(sync->quota, 64u);
    result(gui->submit("cache.prune"));
    EXPECT_EQ(local->prunes, 1);
    services.unregister_service<ILocalUxService>();
    EXPECT_EQ(result(gui->submit("cache.quota", {{"mib", 32}})).at("quota_mib"), 32);
    services.unregister_service<ISyncService>();
}
}
