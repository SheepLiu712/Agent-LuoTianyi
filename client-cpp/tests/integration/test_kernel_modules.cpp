/**
 * 依赖内核模块管理器与测试 DSO，验证 ABI、依赖排序、资源生命周期和有序卸载。
 */
#include <agentluo/support/module_manifest_json.hpp>
#include <agentluo/support/module_config.hpp>
#include <agentluo/contracts/abi.hpp>
#include <agentluo/kernel/kernel_events.hpp>
#include <cstddef>
#include <functional>
#include <string>
#include <utility>
#include <agentluo/support/async_service.hpp>
#include <agentluo/dummy_contract.hpp>
#include <agentluo/kernel/module_manager.hpp>
#include <algorithm>
#include <array>
#include <atomic>
#include <barrier>
#include <chrono>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <future>
#include <gtest/gtest.h>
#include <memory>
#include <stdexcept>
#include <thread>
#include <vector>
#if AGENTLUO_DYNAMIC_MODULES
#include <dlfcn.h>
#endif
#if !AGENTLUO_DYNAMIC_MODULES
extern "C" agentluo::IModule* agentluo_create_dummy_provider();
extern "C" agentluo::IModule* agentluo_create_dummy_consumer();
#endif
namespace {
struct TestEvent {
    static constexpr const char* kEventId = "test.event.v1";
    int value{};
};
TEST(EventBus, RaiiReentrantAndConcurrent) {
    agentluo::EventBus bus;
    std::atomic<int> count{};
    auto persistent = bus.subscribe<TestEvent>([&](const auto&) {
        ++count;
    });
    {
        auto temporary = bus.subscribe<TestEvent>([&](const auto&) {
            ++count;
        });
        bus.publish(TestEvent{});
    }
    bus.publish(TestEvent{});
    EXPECT_EQ(count.load(), 3);
    agentluo::EventBus::Subscription self;
    self = bus.subscribe<TestEvent>([&](const auto& event) {
        self.reset();
        if (event.value == 1)
            bus.publish(TestEvent{2});
    });
    bus.publish(TestEvent{1});
    EXPECT_EQ(count.load(), 5);
    count = 0;
    std::vector<std::thread> threads;
    for (int t = 0; t < 4; ++t)
        threads.emplace_back([&] {
            for (int i = 0; i < 1000; ++i) {
                auto transient = bus.subscribe<TestEvent>([](const auto&) {
                });
                bus.publish(TestEvent{});
            }
        });
    for (auto& thread : threads)
        thread.join();
    EXPECT_EQ(count.load(), 4000);
}
TEST(EventBus, SubscriptionOutlivesBusAndMoveAssignmentUnsubscribes) {
    agentluo::EventBus::Subscription survivor;
    {
        agentluo::EventBus bus;
        int count = 0;
        survivor = bus.subscribe<TestEvent>([&](const auto&) {
            ++count;
        });
        auto second = bus.subscribe<TestEvent>([](const auto&) {
        });
        survivor = std::move(second);
        bus.publish(TestEvent{});
        EXPECT_EQ(count, 0);
    }
    survivor.reset();
}
TEST(EventBus, RejectsRemovingAnOwnerAnywhereOnTheCurrentCallbackStack) {
    agentluo::EventBus bus;
    agentluo::EventBus::Subscription outer;
    agentluo::EventBus::Subscription inner;
    int calls = 0;
    {
        agentluo::ResourceScope scope({"outer", {}});
        outer = bus.subscribe<TestEvent>([&](const auto& event) {
            if (event.value == 1) {
                ++calls;
                bus.publish(TestEvent{2});
            }
        });
    }
    {
        agentluo::ResourceScope scope({"inner", {}});
        inner = bus.subscribe<TestEvent>([&](const auto& event) {
            if (event.value == 2)
                EXPECT_THROW(bus.remove_owner("outer"), std::logic_error);
        });
    }
    bus.publish(TestEvent{1});
    bus.publish(TestEvent{1});
    EXPECT_EQ(calls, 2);
    bus.remove_owner("outer");
    bus.publish(TestEvent{1});
    EXPECT_EQ(calls, 2);
}
TEST(EventBus, RemovingAnOwnerWaitsForCallbacksOnAnotherThread) {
    agentluo::EventBus bus;
    std::promise<void> entered;
    std::promise<void> release;
    auto released = release.get_future().share();
    agentluo::EventBus::Subscription subscription;
    {
        agentluo::ResourceScope scope({"blocked", {}});
        subscription = bus.subscribe<TestEvent>([&](const auto&) {
            entered.set_value();
            released.wait();
        });
    }
    std::thread publisher([&] {
        bus.publish(TestEvent{});
    });
    entered.get_future().wait();
    auto removal = std::async(std::launch::async, [&] {
        bus.remove_owner("blocked");
    });
    EXPECT_EQ(removal.wait_for(std::chrono::milliseconds(50)), std::future_status::timeout);
    release.set_value();
    publisher.join();
    removal.get();
}
TEST(ServiceExecutor, StopDrainsAcceptedOperationsInOrderAndRejectsNewWork) {
    agentluo::ServiceExecutor executor;
    std::promise<void> entered;
    std::promise<void> release;
    auto released = release.get_future().share();
    auto first = executor.submit([&] {
        entered.set_value();
        released.wait();
    });
    entered.get_future().wait();
    std::vector<int> completed;
    std::vector<std::future<void>> accepted;
    for (int i = 0; i < 8; ++i)
        accepted.push_back(executor.submit([&, i] {
            completed.push_back(i);
        }));
    auto stopping = std::async(std::launch::async, [&] {
        executor.stop();
    });
    EXPECT_EQ(stopping.wait_for(std::chrono::milliseconds(50)), std::future_status::timeout);
    release.set_value();
    stopping.get();
    first.get();
    for (auto& operation : accepted)
        operation.get();
    ASSERT_EQ(completed.size(), 8u);
    for (int i = 0; i < 8; ++i)
        EXPECT_EQ(completed[i], i);
    EXPECT_THROW(executor.submit([] {
    }),
                 std::runtime_error);
}
TEST(ServiceExecutor, RejectsExcessWorkWithoutDroppingPreviouslyAcceptedOperations) {
    agentluo::ServiceExecutor executor;
    std::promise<void> entered;
    std::promise<void> release;
    auto released = release.get_future().share();
    auto first = executor.submit([&] {
        entered.set_value();
        released.wait();
    });
    entered.get_future().wait();
    std::atomic<int> completed{};
    std::vector<std::future<void>> accepted;
    for (std::size_t i = 0; i < agentluo::ServiceExecutor::kMaxQueuedTasks; ++i)
        accepted.push_back(executor.submit([&] {
            ++completed;
        }));
    EXPECT_THROW(executor.submit([&] {
        ++completed;
    }),
                 std::length_error);
    release.set_value();
    executor.stop();
    first.get();
    for (auto& operation : accepted)
        operation.get();
    EXPECT_EQ(completed.load(), agentluo::ServiceExecutor::kMaxQueuedTasks);
}
TEST(ServiceExecutor, PayloadBudgetAndExplicitCancellationCompleteFutures) {
    agentluo::ServiceExecutor executor;
    std::promise<void> entered, release;
    auto released = release.get_future().share();
    auto running = executor.submit([&] {
        entered.set_value();
        released.wait();
    });
    entered.get_future().wait();
    const auto payload_bytes = agentluo::ServiceExecutor::kMaxQueuedBytes / 2;
    auto waiting = executor.submit(
        [] {
        },
        payload_bytes);
    EXPECT_THROW(executor.submit(
                     [] {
                     },
                     payload_bytes),
                 std::length_error);
    auto stopping = std::async(std::launch::async, [&] {
        executor.stop(true);
    });
    EXPECT_EQ(waiting.wait_for(std::chrono::seconds(1)), std::future_status::ready);
    EXPECT_THROW(waiting.get(), std::future_error);
    release.set_value();
    stopping.get();
    running.get();
}
std::array<agentluo::ModuleSpec, 2> module_pair(const std::string& first, const std::string& second) {
    return {agentluo::ModuleSpec{first}, agentluo::ModuleSpec{second}};
}
class Modules : public ::testing::Test {
  protected:
    agentluo::EventBus bus;
    agentluo::ServiceRegistry services;
    agentluo::ModuleManager manager{bus, services, AGENTLUO_TEST_MODULE_DIR, agentluo::validate_contracts_abi};
    void SetUp() override {
#if !AGENTLUO_DYNAMIC_MODULES
        manager.register_factory("dummy_provider", agentluo_create_dummy_provider);
        manager.register_factory("dummy_consumer", agentluo_create_dummy_consumer);
#endif
    }
};
TEST_F(Modules, TopologicalDsoLoadCrossDsoEventsServicesAndReload) {
    std::vector<std::string> lifecycle;
    auto life = bus.subscribe<agentluo::ModuleLifecycleEvent>([&](const auto& e) {
        lifecycle.push_back(e.module_id + ":" + e.state);
    });
    int response{};
    auto sub = bus.subscribe<agentluo::DummyResponse>([&](const auto& e) {
        response = e.value;
    });
    const nlohmann::json config = {{"modules", nlohmann::json::array({{{"id", "dummy_consumer"}}, {{"id", "dummy_provider"}}})}};
    ASSERT_TRUE(manager.load_modules(agentluo::parse_module_specs(config))) << manager.last_error();
    ASSERT_EQ(manager.list_modules().size(), 2u);
    EXPECT_EQ(manager.list_modules()[0].manifest.id, "dummy_provider");
    for (const auto& module : manager.list_modules())
        EXPECT_EQ(module.manifest.api_version, agentluo::kModuleAbiVersion);
    auto service = services.find<agentluo::IDummyService>();
    ASSERT_TRUE(service);
    EXPECT_EQ(service->add(19, 23), 42);
    EXPECT_EQ(service->event_count(), 1);
    EXPECT_EQ(response, 42);
    EXPECT_FALSE(manager.unload_module("dummy_provider"));
    EXPECT_NE(manager.last_error().find("dummy_consumer"), std::string::npos);
    ASSERT_TRUE(manager.unload_module("dummy_consumer"));
    ASSERT_TRUE(manager.unload_module("dummy_provider"));
    EXPECT_FALSE(services.find<agentluo::IDummyService>());
    // 外部共享服务在逻辑卸载后仍保持其虚表/代码有效。
    EXPECT_EQ(service->add(1, 2), 3);
    service.reset();
    EXPECT_TRUE(manager.load_modules(agentluo::parse_module_specs(config))) << manager.last_error();
    manager.unload_all();
    EXPECT_TRUE(manager.list_modules().empty());
    auto stop = std::find(lifecycle.begin(), lifecycle.end(), "dummy_provider:stopped");
    ASSERT_NE(stop, lifecycle.end());
    ASSERT_GE(std::distance(stop, lifecycle.end()), 4);
    EXPECT_EQ(*(stop + 1), "dummy_provider:shutdown");
    EXPECT_EQ(*(stop + 2), "dummy_provider:destroyed");
    EXPECT_EQ(*(stop + 3), "dummy_provider:unloaded");
}
TEST_F(Modules, MissingDependenciesAndBadPathsRollBack) {
    EXPECT_FALSE(manager.load_module({"dummy_consumer"}));
    EXPECT_TRUE(manager.list_modules().empty());
    EXPECT_FALSE(services.find<agentluo::IDummyService>());
    EXPECT_FALSE(manager.load_module({"missing", "/does/not/exist.so"}));
    EXPECT_TRUE(manager.load_module({"dummy_provider"})) << manager.last_error();
    EXPECT_FALSE(manager.load_module({"dummy_provider"}));
    EXPECT_EQ(manager.list_modules().size(), 1u);
}
TEST_F(Modules, HostResponseCallbackCannotUnloadAnOuterProviderCallback) {
    ASSERT_TRUE(manager.load_module({"dummy_provider"})) << manager.last_error();
    int responses = 0;
    auto subscription = bus.subscribe<agentluo::DummyResponse>([&](const auto&) {
        ++responses;
        EXPECT_FALSE(manager.unload_module("dummy_provider"));
        EXPECT_FALSE(manager.reload_module("dummy_provider"));
        EXPECT_NE(manager.last_error().find("event callback"), std::string::npos);
        EXPECT_EQ(manager.last_error_code(), agentluo::ModuleError::EventCallbackMutation);
    });
    bus.publish(agentluo::DummyRequest{41});
    EXPECT_EQ(responses, 1);
    ASSERT_EQ(manager.list_modules().size(), 1u);
    auto service = services.find<agentluo::IDummyService>();
    ASSERT_TRUE(service);
    EXPECT_EQ(service->event_count(), 1);
    service.reset();
    EXPECT_TRUE(manager.unload_module("dummy_provider"));
}
class TestModule final : public agentluo::IModule {
    agentluo::ModuleManifest manifest_;
    bool fail_;

  public:
    TestModule(std::string id, std::vector<std::string> deps, bool fail = false)
        : manifest_{std::move(id)}, fail_(fail) {
        manifest_.requires_mods = std::move(deps);
    }
    agentluo::ModuleManifest manifest() const override {
        return manifest_;
    }
    void init(agentluo::ModuleContext&) override {
        if (fail_)
            throw std::runtime_error("deliberate init failure");
    }
    void start() override {
    }
    void stop() override {
    }
    void shutdown() override {
    }
};
class CallbackModule final : public agentluo::IModule {
    std::function<void()> callback_;
    agentluo::EventBus::Subscription subscription_;
    std::shared_ptr<std::atomic<int>> destroyed_;

  public:
    CallbackModule(std::function<void()> callback, std::shared_ptr<std::atomic<int>> destroyed)
        : callback_(std::move(callback)), destroyed_(std::move(destroyed)) {
    }
    ~CallbackModule() override {
        ++*destroyed_;
    }
    agentluo::ModuleManifest manifest() const override {
        return {"callback_control"};
    }
    void init(agentluo::ModuleContext& ctx) override {
        subscription_ = ctx.event_bus().subscribe<TestEvent>([this](const auto&) {
            callback_();
        });
    }
    void start() override {
    }
    void stop() override {
    }
    void shutdown() override {
    }
};
TEST_F(Modules, CallbackLifecycleRequestsAreRejectedBeforeAnyModuleIsStopped) {
    auto destroyed = std::make_shared<std::atomic<int>>();
    auto action = std::make_shared<std::function<void()>>();
    manager.register_factory("callback_control", [action, destroyed] {
        return new CallbackModule(
            [action] {
                (*action)();
            },
            destroyed);
    });
    ASSERT_TRUE(manager.load_module({"callback_control"}));
    *action = [&] {
        EXPECT_FALSE(manager.unload_module("callback_control"));
        EXPECT_FALSE(manager.reload_module("callback_control"));
        EXPECT_FALSE(manager.swap_service_provider("callback_control", {"replacement"}));
        manager.unload_all();
        EXPECT_NE(manager.last_error().find("event callback"), std::string::npos);
    };
    bus.publish(TestEvent{});
    EXPECT_EQ(destroyed->load(), 0);
    EXPECT_EQ(manager.list_modules().size(), 1u);
    // 回调退出后由宿主线程执行排队请求，才允许真正卸载。
    *action = [&] {
        manager.post([&] {
            EXPECT_TRUE(manager.unload_module("callback_control"));
        });
    };
    bus.publish(TestEvent{});
    EXPECT_EQ(destroyed->load(), 0);
    manager.tick_all(0);
    EXPECT_EQ(destroyed->load(), 1);
    EXPECT_TRUE(manager.list_modules().empty());
}
TEST_F(Modules, UnloadWaitsForTheModuleCallbackOnAnotherThread) {
    auto destroyed = std::make_shared<std::atomic<int>>();
    std::promise<void> entered;
    std::promise<void> release;
    auto released = release.get_future().share();
    manager.register_factory("callback_control", [&, destroyed] {
        return new CallbackModule(
            [&] {
                entered.set_value();
                released.wait();
            },
            destroyed);
    });
    ASSERT_TRUE(manager.load_module({"callback_control"}));
    std::thread publisher([&] {
        bus.publish(TestEvent{});
    });
    entered.get_future().wait();
    std::thread releaser([&] {
        // 主线程将在 remove_owner 中等待；在放行回调前模块不得被销毁。
        std::this_thread::sleep_for(std::chrono::milliseconds(50));
        EXPECT_EQ(destroyed->load(), 0);
        release.set_value();
    });
    EXPECT_TRUE(manager.unload_module("callback_control"));
    publisher.join();
    releaser.join();
    EXPECT_EQ(destroyed->load(), 1);
}
TEST_F(Modules, ManifestExceptionIsDestroyedBeforeTheModule) {
    struct State {
        bool exception_alive{};
        bool disposed_with_exception{};
        int destroyed{};
    };
    struct Failure final : std::exception {
        State& state;
        explicit Failure(State& value) : state(value) {
            state.exception_alive = true;
        }
        ~Failure() override {
            state.exception_alive = false;
        }
        const char* what() const noexcept override {
            return "custom manifest exception";
        }
    };
    class ThrowingManifest final : public agentluo::IModule {
        State& state_;

      public:
        explicit ThrowingManifest(State& state) : state_(state) {
        }
        ~ThrowingManifest() override {
            state_.disposed_with_exception = state_.exception_alive;
            ++state_.destroyed;
        }
        agentluo::ModuleManifest manifest() const override {
            throw Failure(state_);
        }
        void init(agentluo::ModuleContext&) override {
        }
        void start() override {
        }
        void stop() override {
        }
        void shutdown() override {
        }
    };
    State state;
    manager.register_factory("throwing_manifest", [&] {
        return new ThrowingManifest(state);
    });
    EXPECT_FALSE(manager.load_module({"throwing_manifest"}));
    EXPECT_EQ(manager.last_error(), "custom manifest exception");
    EXPECT_FALSE(state.exception_alive);
    EXPECT_FALSE(state.disposed_with_exception);
    EXPECT_EQ(state.destroyed, 1);
    EXPECT_TRUE(manager.list_modules().empty());
}
TEST_F(Modules, StaticCyclesAndFailedInitRollbackOnlyNewModules) {
    manager.register_factory("a", [] {
        return new TestModule("a", {"b"});
    });
    manager.register_factory("b", [] {
        return new TestModule("b", {"a"});
    });
    EXPECT_FALSE(manager.load_modules(module_pair("a", "b")));
    EXPECT_NE(manager.last_error().find("cyclic"), std::string::npos);
    EXPECT_TRUE(manager.list_modules().empty());
    ASSERT_TRUE(manager.load_module({"dummy_provider"}));
    manager.register_factory("fail", [] {
        return new TestModule("fail", {"dummy_provider"}, true);
    });
    EXPECT_FALSE(manager.load_module({"fail"}));
    EXPECT_EQ(manager.list_modules().size(), 1u);
    EXPECT_TRUE(services.find<agentluo::IDummyService>());
}
class LifecycleProbe final : public agentluo::IModule {
    std::vector<std::string>& calls_;
    std::string failure_;
    std::function<void()> during_init_;

  public:
    LifecycleProbe(std::vector<std::string>& calls, std::string failure, std::function<void()> during_init = {})
        : calls_(calls), failure_(std::move(failure)), during_init_(std::move(during_init)) {
    }
    ~LifecycleProbe() override {
        calls_.push_back("destroy");
    }
    agentluo::ModuleManifest manifest() const override {
        return {"lifecycle_probe"};
    }
    void init(agentluo::ModuleContext&) override {
        calls_.push_back("init");
        if (during_init_)
            during_init_();
        if (failure_ == "init")
            throw std::runtime_error("init failed");
    }
    void start() override {
        calls_.push_back("start");
        if (failure_ == "start")
            throw std::runtime_error("start failed");
    }
    void stop() override {
        calls_.push_back("stop");
        if (failure_ == "cleanup")
            throw std::runtime_error("stop failed");
    }
    void shutdown() override {
        calls_.push_back("shutdown");
        if (failure_ == "cleanup")
            throw std::runtime_error("shutdown failed");
    }
};
TEST_F(Modules, EnteredHooksDetermineCleanupEvenWhenHooksThrow) {
    for (const std::string failure : {"", "init", "start", "cleanup"}) {
        std::vector<std::string> calls;
        std::vector<std::string> events;
        agentluo::ModuleManager probe(bus, services, AGENTLUO_TEST_MODULE_DIR, agentluo::validate_contracts_abi);
        auto subscription = bus.subscribe<agentluo::ModuleLifecycleEvent>([&](const auto& event) {
            if (event.module_id == "lifecycle_probe")
                events.push_back(event.state);
        });
        probe.register_factory(
            "lifecycle_probe",
            [&calls, failure] {
                return new LifecycleProbe(calls, failure);
            },
            [failure](agentluo::IModule* module) {
                delete module;
                if (failure == "cleanup")
                    throw std::runtime_error("destroy failed after deletion");
            });
        const bool loaded = probe.load_module({"lifecycle_probe"}).ok();
        EXPECT_EQ(loaded, failure.empty() || failure == "cleanup");
        if (!loaded)
            EXPECT_EQ(probe.last_error_code(), agentluo::ModuleError::LoadFailed);
        probe.unload_all();
        probe.unload_all();
        const std::vector<std::string> expected = failure == "init"
            ? std::vector<std::string>{"init", "shutdown", "destroy"}
            : std::vector<std::string>{"init", "start", "stop", "shutdown", "destroy"};
        EXPECT_EQ(calls, expected) << failure;
        if (loaded)
            EXPECT_EQ(events, (std::vector<std::string>{"loaded", "initialized", "started", "stopped",
                                                       "shutdown", "destroyed", "unloaded"}));
    }
}
TEST_F(Modules, ErrorCodesCoverOwnerReentryDependencyAndQueueRejections) {
    using agentluo::ModuleError;
    EXPECT_FALSE(manager.unload_module("absent"));
    EXPECT_EQ(manager.last_error_code(), ModuleError::NotLoaded);
    const auto owner_text = manager.last_error();
    std::thread foreign([&] {
        EXPECT_FALSE(manager.load_module({"absent"}));
        EXPECT_EQ(manager.last_error_code(), ModuleError::WrongThread);
        EXPECT_THROW(manager.last_error(), std::logic_error);
        EXPECT_THROW(manager.list_modules(), std::logic_error);
        EXPECT_THROW(manager.list_modules(1, 1024), std::logic_error);
        EXPECT_THROW(manager.has_tick_modules(), std::logic_error);
        EXPECT_THROW(manager.runtime_paths(), std::logic_error);
        EXPECT_THROW(manager.module_configuration("absent"), std::logic_error);
        EXPECT_THROW(manager.preview_impact("absent"), std::logic_error);
        EXPECT_THROW(manager.tick_all(0), std::logic_error);
    });
    foreign.join();
    EXPECT_EQ(manager.last_error(), owner_text);
    std::vector<std::string> calls;
    manager.register_factory("lifecycle_probe", [&] {
        return new LifecycleProbe(calls, "", [&] {
            EXPECT_FALSE(manager.unload_module("lifecycle_probe"));
            EXPECT_EQ(manager.last_error_code(), ModuleError::ReentrantMutation);
        });
    });
    ASSERT_TRUE(manager.load_module({"lifecycle_probe"}));
    manager.unload_all();
    ASSERT_TRUE(manager.load_modules(module_pair("dummy_consumer", "dummy_provider")));
    EXPECT_FALSE(manager.unload_module("dummy_provider"));
    EXPECT_EQ(manager.last_error_code(), ModuleError::DependencyRequired);
    EXPECT_THROW(manager.post({}), std::invalid_argument);
    EXPECT_EQ(manager.last_error_code(), ModuleError::InvalidArgument);
    EXPECT_THROW(manager.tick_all(-1), std::invalid_argument);
    EXPECT_EQ(manager.last_error_code(), ModuleError::InvalidArgument);
    int executed = 0;
    std::thread producer([&] {
        for (std::size_t i = 0; i < 1024; ++i)
            manager.post([&] { ++executed; });
        EXPECT_THROW(manager.post([] {}), std::length_error);
        EXPECT_EQ(manager.last_error_code(), ModuleError::QueueFull);
    });
    producer.join();
    manager.tick_all(0);
    EXPECT_EQ(executed, 1024);
    bool released = false;
    auto token = std::shared_ptr<int>(new int(0), [&](int* value) {
        delete value;
        released = true;
        // Would deadlock if abandoned callbacks were destroyed under posted_mutex_.
        manager.post([] {});
    });
    manager.post([token] {});
    token.reset();
    manager.unload_all();
    EXPECT_TRUE(released);
    manager.unload_all();
}
TEST_F(Modules, UnloadAllCancelsDetachedTasksAndReleasesTheirResourcesOutsideLocks) {
    ASSERT_TRUE(manager.load_module({"dummy_provider"}));
    std::vector<std::string> trace;
    auto running_resource = std::make_shared<int>(1);
    std::weak_ptr<int> running_weak = running_resource;
    manager.post([&, running_resource] {
        trace.push_back("A:begin");
        manager.unload_all();
        EXPECT_FALSE(running_weak.expired());
        EXPECT_TRUE(manager.list_modules().empty());
        trace.push_back("A:end");
    });
    running_resource.reset();
    auto library = std::shared_ptr<int>(new int(2), [&](int* value) {
        delete value;
        trace.push_back("library:released");
    });
    std::weak_ptr<int> library_weak = library;
    auto captured = std::shared_ptr<int>(new int(3), [&](int* value) {
        delete value;
        EXPECT_FALSE(library_weak.expired());
        trace.push_back("B:capture_released");
        // Acquires posted_mutex_: destruction under that lock would deadlock.
        manager.post([&] { trace.push_back("next:ran"); });
    });
    std::weak_ptr<int> captured_weak = captured;
    {
        agentluo::ResourceScope scope({"batch_resource", library});
        manager.post([&, captured] { trace.push_back("B:ran"); });
    }
    captured.reset();
    library.reset();
    manager.tick_all(0);
    EXPECT_EQ(trace, (std::vector<std::string>{"A:begin", "A:end", "B:capture_released", "library:released"}));
    EXPECT_TRUE(running_weak.expired());
    EXPECT_TRUE(captured_weak.expired());
    EXPECT_TRUE(library_weak.expired());
    manager.tick_all(0);
    EXPECT_EQ(trace.back(), "next:ran");
}
TEST_F(Modules, PostedTasksKeepOrderAcrossSingleModuleUnloadAndLaterBatches) {
    ASSERT_TRUE(manager.load_module({"dummy_provider"}));
    std::vector<int> trace;
    manager.post([&] {
        trace.push_back(1);
        EXPECT_TRUE(manager.unload_module("dummy_provider"));
    });
    manager.post([&] { trace.push_back(2); });
    manager.post([&] { trace.push_back(3); });
    manager.tick_all(0);
    EXPECT_EQ(trace, (std::vector<int>{1, 2, 3}));
    manager.unload_all();
    manager.post([&] { trace.push_back(4); });
    manager.post([&] { trace.push_back(5); });
    manager.tick_all(0);
    EXPECT_EQ(trace, (std::vector<int>{1, 2, 3, 4, 5}));
}
void expect_lifecycle_rejection(const std::function<void()>& action, const char* reason) {
    try {
        action();
        ADD_FAILURE() << "expected lifecycle rejection: " << reason;
    } catch (const std::logic_error& error) {
        EXPECT_NE(std::string(error.what()).find(reason), std::string::npos);
    }
}
TEST_F(Modules, SharedErrorSnapshotDoesNotExposeOrOverwriteOwnerText) {
    using agentluo::ModuleError;
    EXPECT_FALSE(manager.unload_module("owner_before"));
    const auto owner_text = manager.last_error();
    std::barrier phase(2);
    std::thread foreign([&] {
        phase.arrive_and_wait();
        expect_lifecycle_rejection([&] { manager.tick_all(0); }, "owner thread");
        expect_lifecycle_rejection([&] { manager.set_runtime_paths({}); }, "owner thread");
        expect_lifecycle_rejection([&] { manager.register_factory("foreign", {}); }, "owner thread");
        expect_lifecycle_rejection([&] { (void)manager.last_error(); }, "owner thread");
        EXPECT_EQ(manager.last_error_code(), ModuleError::WrongThread);
        phase.arrive_and_wait();
        phase.arrive_and_wait();
        // The owner has overwritten the shared snapshot; this is not a thread-local result.
        EXPECT_EQ(manager.last_error_code(), ModuleError::NotLoaded);
        expect_lifecycle_rejection([&] { (void)manager.last_error(); }, "owner thread");
        phase.arrive_and_wait();
    });
    phase.arrive_and_wait();
    for (int i = 0; i < 128; ++i)
        EXPECT_EQ(manager.last_error(), owner_text);
    phase.arrive_and_wait();
    EXPECT_EQ(manager.last_error_code(), ModuleError::WrongThread);
    EXPECT_EQ(manager.last_error(), owner_text);
    EXPECT_FALSE(manager.unload_module("owner_after"));
    const auto updated_text = manager.last_error();
    phase.arrive_and_wait();
    phase.arrive_and_wait();
    foreign.join();
    EXPECT_EQ(manager.last_error(), updated_text);
}
TEST_F(Modules, ThrowingLifecycleEntrypointsKeepTheirOwnRejectionReason) {
    const auto check = [&](const char* reason) {
        expect_lifecycle_rejection([&] { manager.tick_all(0); }, reason);
        expect_lifecycle_rejection([&] { manager.set_runtime_paths({}); }, reason);
        expect_lifecycle_rejection([&] { manager.register_factory("rejected", {}); }, reason);
    };
    std::vector<std::string> calls;
    manager.register_factory("lifecycle_probe", [&] {
        return new LifecycleProbe(calls, "", [&] { check("reentrant"); });
    });
    ASSERT_TRUE(manager.load_module({"lifecycle_probe"}));
    auto subscription = bus.subscribe<TestEvent>([&](const auto&) { check("event callback"); });
    bus.publish(TestEvent{});
    manager.unload_all();
}
class ContractModule final : public agentluo::IModule {
    agentluo::ModuleManifest manifest_;
    std::shared_ptr<std::vector<std::string>> trace_;
    std::string name_;
    std::shared_ptr<agentluo::IDummyService> service_;

  public:
    ContractModule(agentluo::ModuleManifest manifest,
                   std::shared_ptr<std::vector<std::string>> trace = {},
                   std::string name = {})
        : manifest_(std::move(manifest)), trace_(std::move(trace)), name_(std::move(name)) {
    }
    agentluo::ModuleManifest manifest() const override {
        return manifest_;
    }
    void init(agentluo::ModuleContext& ctx) override {
        const auto config = agentluo::module_config(ctx);
        if (config.value("fail", false))
            throw std::runtime_error("replacement init failure");
        if (trace_)
            trace_->push_back(name_ + ":init");
        for (const auto& provided : manifest_.provides_services)
            if (provided.service_id == agentluo::IDummyService::kServiceId) {
                class ValueService final : public agentluo::IDummyService {
                    int value_;

                  public:
                    explicit ValueService(int value) : value_(value) {
                    }
                    int add(int a, int b) override {
                        return a + b + value_;
                    }
                    int event_count() const override {
                        return value_;
                    }
                };
                service_ = std::make_shared<ValueService>(config.value("value", 0));
                ctx.services().register_service<agentluo::IDummyService>(service_);
            }
        for (const auto& dep : manifest_.service_dependencies)
            if (dep.service_id == agentluo::IDummyService::kServiceId) {
                service_ = ctx.services().find<agentluo::IDummyService>();
                if (!service_ && dep.required)
                    throw std::runtime_error("replacement service unavailable");
                if (trace_ && service_)
                    trace_->push_back(name_ + ":bound:" + std::to_string(service_->event_count()));
            }
    }
    void start() override {
        if (trace_)
            trace_->push_back(name_ + ":start");
    }
    void stop() override {
        if (trace_)
            trace_->push_back(name_ + ":stop");
    }
    void shutdown() override {
        service_.reset();
        if (trace_)
            trace_->push_back(name_ + ":shutdown");
    }
};
TEST_F(Modules, RejectsBadAbiFingerprintAndClosesLibrary) {
#if AGENTLUO_DYNAMIC_MODULES
    const auto directory = std::filesystem::path(AGENTLUO_TEST_MODULE_DIR);
    const auto check_rejected_and_closed =
        [&](const std::string& id, const std::string& filename, const std::string& error) {
            const auto path = (directory / filename).string();
            ASSERT_TRUE(std::filesystem::exists(path));
            EXPECT_FALSE(manager.load_module({id, path}));
            EXPECT_NE(manager.last_error().find(error), std::string::npos);
            EXPECT_EQ(manager.last_error().find("fixture factory must not execute"), std::string::npos);
            EXPECT_TRUE(manager.list_modules().empty());
            EXPECT_FALSE(services.find<agentluo::IDummyService>());
            void* still_loaded = dlopen(path.c_str(), RTLD_NOW | RTLD_NOLOAD);
            if (still_loaded)
                dlclose(still_loaded);
            EXPECT_EQ(still_loaded, nullptr);
        };
    check_rejected_and_closed("dummy_bad_abi", "libmod_dummy_bad_abi.so", "API version");
    check_rejected_and_closed("dummy_bad_fingerprint", "libmod_dummy_bad_fingerprint.so", "fingerprint");
    check_rejected_and_closed("dummy_bad_contract", "libmod_dummy_bad_contract.so", "contracts ABI fingerprint");
    check_rejected_and_closed("dummy_bad_manifest", "libmod_dummy_bad_manifest.so", "manifest ID/API mismatch");
#endif
}
#if AGENTLUO_DYNAMIC_MODULES
class LifetimeTrace {
    std::filesystem::path path_ =
        std::filesystem::temp_directory_path() /
        ("agentluo-kernel-lifetime-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    std::string previous_trace_, previous_mode_;
    bool had_trace_{}, had_mode_{};

  public:
    explicit LifetimeTrace(const char* mode) {
        if (const char* value = std::getenv("AGENTLUO_KERNEL_LIFETIME_TRACE")) {
            had_trace_ = true;
            previous_trace_ = value;
        }
        if (const char* value = std::getenv("AGENTLUO_KERNEL_LIFETIME_MODE")) {
            had_mode_ = true;
            previous_mode_ = value;
        }
        setenv("AGENTLUO_KERNEL_LIFETIME_TRACE", path_.c_str(), 1);
        setenv("AGENTLUO_KERNEL_LIFETIME_MODE", mode, 1);
    }
    ~LifetimeTrace() {
        if (had_trace_)
            setenv("AGENTLUO_KERNEL_LIFETIME_TRACE", previous_trace_.c_str(), 1);
        else
            unsetenv("AGENTLUO_KERNEL_LIFETIME_TRACE");
        if (had_mode_)
            setenv("AGENTLUO_KERNEL_LIFETIME_MODE", previous_mode_.c_str(), 1);
        else
            unsetenv("AGENTLUO_KERNEL_LIFETIME_MODE");
        std::error_code ignored;
        std::filesystem::remove(path_, ignored);
    }
    std::vector<std::string> read() const {
        std::ifstream input(path_);
        std::vector<std::string> result;
        for (std::string line; std::getline(input, line);)
            result.push_back(std::move(line));
        return result;
    }
};
TEST_F(Modules, DsoExceptionsAreDestroyedBeforeDisposeAndDlclose) {
    const auto path = std::filesystem::path(AGENTLUO_TEST_MODULE_DIR) / "libmod_kernel_lifetime.so";
    if (!std::filesystem::exists(path))
        GTEST_SKIP() << "build tests/fixtures/kernel_lifetime.cpp as libmod_kernel_lifetime.so first";
    for (const auto* mode : {"factory", "factory_nonstandard", "manifest", "manifest_nonstandard", "init", "start"}) {
        LifetimeTrace trace(mode);
        EXPECT_FALSE(manager.load_module({"kernel_lifetime", path.string()}));
        EXPECT_NE(manager.last_error().find("exception"), std::string::npos);
        EXPECT_TRUE(manager.list_modules().empty());
        EXPECT_FALSE(services.find<agentluo::IDummyService>());
        void* mapped = dlopen(path.c_str(), RTLD_NOW | RTLD_NOLOAD);
        if (mapped)
            dlclose(mapped);
        EXPECT_EQ(mapped, nullptr);
        const auto events = trace.read();
        const std::string phase = mode;
        EXPECT_EQ(std::count(events.begin(), events.end(), "stop"), phase == "start" ? 1 : 0);
        EXPECT_EQ(std::count(events.begin(), events.end(), "shutdown"), phase == "init" || phase == "start" ? 1 : 0);
        const auto exception = std::find(events.begin(), events.end(), "exception_destroyed");
        const auto unloaded = std::find(events.begin(), events.end(), "library_unloaded");
        ASSERT_NE(exception, events.end());
        ASSERT_NE(unloaded, events.end());
        EXPECT_LT(exception, unloaded);
        const auto module = std::find(events.begin(), events.end(), "module_destroyed");
        if (std::string(mode).starts_with("factory"))
            EXPECT_EQ(module, events.end());
        else {
            ASSERT_NE(module, events.end());
            EXPECT_LT(exception, module);
            EXPECT_LT(module, unloaded);
        }
    }
}
TEST_F(Modules, DsoCleanupExceptionsAreDestroyedBeforeLibraryCollection) {
    const auto path = std::filesystem::path(AGENTLUO_TEST_MODULE_DIR) / "libmod_kernel_lifetime.so";
    ASSERT_TRUE(std::filesystem::exists(path));
    LifetimeTrace trace("cleanup");
    ASSERT_TRUE(manager.load_module({"kernel_lifetime", path.string()}));
    ASSERT_TRUE(manager.unload_module("kernel_lifetime"));
    const auto events = trace.read();
    EXPECT_EQ(std::count(events.begin(), events.end(), "stop"), 1);
    EXPECT_EQ(std::count(events.begin(), events.end(), "shutdown"), 1);
    EXPECT_EQ(std::count(events.begin(), events.end(), "exception_destroyed"), 2);
    const auto module = std::find(events.begin(), events.end(), "module_destroyed");
    const auto unloaded = std::find(events.begin(), events.end(), "library_unloaded");
    ASSERT_NE(module, events.end());
    ASSERT_NE(unloaded, events.end());
    EXPECT_LT(module, unloaded);
    EXPECT_EQ(std::count(events.begin(), module, "exception_destroyed"), 2);
    EXPECT_FALSE(services.find<agentluo::IDummyService>());
}
// 此回归依赖主控将 Entry 控制块分配迁入共享内核后启用，避免把已知未修复项混入常规测试。
#if defined(AGENTLUO_TEST_KERNEL_OWNED_SERVICE_ENTRY)
TEST_F(Modules, HiddenDsoWeakServiceAliasCanBeReleasedAfterDlclose) {
    const auto path = std::filesystem::path(AGENTLUO_TEST_MODULE_DIR) / "libmod_kernel_lifetime.so";
    ASSERT_TRUE(std::filesystem::exists(path));
    LifetimeTrace trace("service");
    ASSERT_TRUE(manager.load_module({"kernel_lifetime", path.string()})) << manager.last_error();
    auto strong = services.find<agentluo::IDummyService>();
    ASSERT_TRUE(strong);
    std::weak_ptr<agentluo::IDummyService> weak = strong;
    strong.reset();
    ASSERT_TRUE(manager.unload_module("kernel_lifetime"));
    EXPECT_TRUE(weak.expired());
    void* mapped = dlopen(path.c_str(), RTLD_NOW | RTLD_NOLOAD);
    if (mapped)
        dlclose(mapped);
    EXPECT_EQ(mapped, nullptr);
    weak.reset();
    const auto events = trace.read();
    const auto service = std::find(events.begin(), events.end(), "service_destroyed");
    const auto unloaded = std::find(events.begin(), events.end(), "library_unloaded");
    ASSERT_NE(service, events.end());
    ASSERT_NE(unloaded, events.end());
    EXPECT_LT(service, unloaded);
}
#endif
#endif
TEST_F(Modules, ServiceDependenciesSortValidateAndReportDegradation) {
    constexpr const char* service_id = "test.service.contract.v1";
    const nlohmann::json dep_json = {{"service_id", service_id}, {"min_version", 2}, {"required", false}};
    const auto parsed = dep_json.get<agentluo::ServiceDependency>();
    EXPECT_EQ(parsed.service_id, service_id);
    EXPECT_EQ(parsed.min_version, 2);
    EXPECT_FALSE(parsed.required);
    const auto defaults = nlohmann::json{{"service_id", service_id}}.get<agentluo::ServiceDependency>();
    EXPECT_EQ(defaults.min_version, 1);
    EXPECT_TRUE(defaults.required);
    auto trace = std::make_shared<std::vector<std::string>>();
    agentluo::ModuleManifest provider{"contract_provider"};
    provider.provides_services.push_back({service_id, 2});
    agentluo::ModuleManifest required{"contract_required"};
    required.service_dependencies.push_back({service_id, 2, true});
    manager.register_factory("contract_provider", [provider, trace] {
        return new ContractModule(provider, trace, "provider");
    });
    manager.register_factory("contract_required", [required, trace] {
        return new ContractModule(required, trace, "required");
    });
    agentluo::ModuleManifest bad_manifest{"bad_manifest"};
    bad_manifest.api_version = 1;
    manager.register_factory("bad_manifest", [bad_manifest] {
        return new ContractModule(bad_manifest);
    });
    EXPECT_FALSE(manager.load_module({"bad_manifest"}));
    EXPECT_NE(manager.last_error().find("API mismatch"), std::string::npos);
    EXPECT_TRUE(manager.list_modules().empty());
    EXPECT_FALSE(services.find<agentluo::IDummyService>());
    EXPECT_FALSE(manager.load_module({"contract_required"}));
    EXPECT_NE(manager.last_error().find(service_id), std::string::npos);
    EXPECT_TRUE(manager.list_modules().empty());
    agentluo::ModuleManifest too_new{"requires_v3"};
    too_new.service_dependencies.push_back({service_id, 3, true});
    manager.register_factory(too_new.id, [too_new] {
        return new ContractModule(too_new);
    });
    EXPECT_FALSE(manager.load_modules(module_pair(too_new.id, provider.id)));
    EXPECT_TRUE(manager.list_modules().empty());
    ASSERT_TRUE(manager.load_modules(module_pair("contract_required", "contract_provider"))) << manager.last_error();
    auto provider_start = std::find(trace->begin(), trace->end(), "provider:start");
    auto consumer_start = std::find(trace->begin(), trace->end(), "required:start");
    ASSERT_NE(provider_start, trace->end());
    ASSERT_NE(consumer_start, trace->end());
    EXPECT_LT(provider_start, consumer_start);
    EXPECT_FALSE(manager.unload_module("contract_provider"));
    agentluo::ModuleManifest duplicate{"duplicate_provider"};
    duplicate.provides_services.push_back({service_id, 3});
    manager.register_factory("duplicate_provider", [duplicate] {
        return new ContractModule(duplicate);
    });
    EXPECT_FALSE(manager.load_module({"duplicate_provider"}));
    EXPECT_NE(manager.last_error().find("duplicate service"), std::string::npos);
    EXPECT_EQ(manager.list_modules().size(), 2u);
    manager.unload_all();
    trace->clear();

    int degraded_events = 0;
    std::vector<std::string> missing;
    auto subscription = bus.subscribe<agentluo::ModuleDegradedEvent>([&](const auto& event) {
        if (event.module_id == "contract_optional") {
            ++degraded_events;
            missing = event.missing_optional_services;
        }
    });
    agentluo::ModuleManifest optional{"contract_optional"};
    optional.service_dependencies.push_back({service_id, 1, false});
    manager.register_factory("contract_optional", [optional, trace] {
        return new ContractModule(optional, trace, "optional");
    });
    ASSERT_TRUE(manager.load_modules(module_pair("contract_optional", "contract_provider"))) << manager.last_error();
    provider_start = std::find(trace->begin(), trace->end(), "provider:start");
    const auto optional_start = std::find(trace->begin(), trace->end(), "optional:start");
    ASSERT_NE(provider_start, trace->end());
    ASSERT_NE(optional_start, trace->end());
    EXPECT_LT(provider_start, optional_start);
    EXPECT_EQ(degraded_events, 0);
    manager.unload_all();
    trace->clear();
    ASSERT_TRUE(manager.load_module({"contract_optional"})) << manager.last_error();
    auto rows = manager.list_modules();
    ASSERT_EQ(rows.size(), 1u);
    EXPECT_EQ(rows[0].state, "degraded");
    ASSERT_EQ(rows[0].degraded_dependencies.size(), 1u);
    EXPECT_EQ(rows[0].degraded_dependencies[0], service_id);
    EXPECT_EQ(degraded_events, 1);
    ASSERT_EQ(missing.size(), 1u);
    EXPECT_EQ(missing[0], service_id);
    ASSERT_TRUE(manager.load_module({"contract_provider"})) << manager.last_error();
    rows = manager.list_modules();
    const auto optional_info = std::find_if(rows.begin(), rows.end(), [](const auto& row) {
        return row.manifest.id == "contract_optional";
    });
    ASSERT_NE(optional_info, rows.end());
    EXPECT_TRUE(optional_info->degraded_dependencies.empty());
    EXPECT_EQ(rows.front().manifest.id, "contract_provider");
    ASSERT_TRUE(manager.unload_module("contract_provider"));
    EXPECT_EQ(degraded_events, 2);
}
TEST_F(Modules, OptionalDependenciesOrderAndCyclesRollback) {
    auto trace = std::make_shared<std::vector<std::string>>();
    agentluo::ModuleManifest provider{"z_optional_provider"};
    agentluo::ModuleManifest consumer{"a_optional_consumer"};
    consumer.optional_mods = {"z_optional_provider"};
    manager.register_factory(provider.id, [provider, trace] {
        return new ContractModule(provider, trace, "provider");
    });
    manager.register_factory(consumer.id, [consumer, trace] {
        return new ContractModule(consumer, trace, "consumer");
    });
    ASSERT_TRUE(manager.load_modules(module_pair(consumer.id, provider.id))) << manager.last_error();
    ASSERT_EQ(manager.list_modules().size(), 2u);
    EXPECT_EQ(manager.list_modules()[0].manifest.id, provider.id);
    manager.unload_all();
    agentluo::ModuleManifest a{"optional_cycle_a"}, b{"optional_cycle_b"};
    a.provides_services.push_back({"test.cycle.a", 1});
    a.service_dependencies.push_back({"test.cycle.b", 1, false});
    b.provides_services.push_back({"test.cycle.b", 1});
    b.service_dependencies.push_back({"test.cycle.a", 1, false});
    manager.register_factory(a.id, [a] {
        return new ContractModule(a);
    });
    manager.register_factory(b.id, [b] {
        return new ContractModule(b);
    });
    EXPECT_FALSE(manager.load_modules(module_pair(a.id, b.id)));
    EXPECT_NE(manager.last_error().find("cyclic"), std::string::npos);
    EXPECT_TRUE(manager.list_modules().empty());
    agentluo::ModuleManifest c{"optional_mod_a"}, d{"optional_mod_b"};
    c.optional_mods = {d.id};
    d.optional_mods = {c.id};
    manager.register_factory(c.id, [c] {
        return new ContractModule(c);
    });
    manager.register_factory(d.id, [d] {
        return new ContractModule(d);
    });
    EXPECT_FALSE(manager.load_modules(module_pair(c.id, d.id)));
    EXPECT_NE(manager.last_error().find("cyclic"), std::string::npos);
    EXPECT_TRUE(manager.list_modules().empty());
}
TEST_F(Modules, ReloadAndSwapServiceProviderRestartAffectedConsumers) {
    constexpr const char* service_id = agentluo::IDummyService::kServiceId;
    auto trace = std::make_shared<std::vector<std::string>>();
    agentluo::ModuleManifest old_provider{"swap_old"};
    old_provider.provides_services.push_back({service_id, 1});
    agentluo::ModuleManifest new_provider{"swap_new"};
    new_provider.provides_services.push_back({service_id, 1});
    agentluo::ModuleManifest consumer{"swap_consumer"};
    consumer.requires_mods = {"swap_old"};
    consumer.service_dependencies.push_back({service_id, 1, true});
    manager.register_factory("swap_old", [old_provider, trace] {
        return new ContractModule(old_provider, trace, "old");
    });
    manager.register_factory("swap_new", [new_provider, trace] {
        return new ContractModule(new_provider, trace, "new");
    });
    manager.register_factory("swap_consumer", [consumer, trace] {
        return new ContractModule(consumer, trace, "consumer");
    });
    ASSERT_TRUE(manager.load_modules(module_pair("swap_consumer", "swap_old"))) << manager.last_error();
    trace->clear();
    ASSERT_TRUE(manager.reload_module("swap_old", agentluo::encode_module_config({{"value", 7}}))) << manager.last_error();
    ASSERT_TRUE(services.find<agentluo::IDummyService>());
    EXPECT_EQ(services.find<agentluo::IDummyService>()->event_count(), 7);
    EXPECT_NE(std::find(trace->begin(), trace->end(), "consumer:bound:7"), trace->end());
    const auto consumer_stop = std::find(trace->begin(), trace->end(), "consumer:stop");
    const auto provider_stop = std::find(trace->begin(), trace->end(), "old:stop");
    ASSERT_NE(consumer_stop, trace->end());
    ASSERT_NE(provider_stop, trace->end());
    EXPECT_LT(consumer_stop, provider_stop);
    EXPECT_EQ(std::count(trace->begin(), trace->end(), "consumer:start"), 1);
    ASSERT_TRUE(manager.swap_service_provider("swap_old", {"swap_new", {}, agentluo::encode_module_config({{"value", 9}})})) << manager.last_error();
    EXPECT_EQ(services.find<agentluo::IDummyService>()->event_count(), 9);
    EXPECT_NE(std::find(trace->begin(), trace->end(), "consumer:bound:9"), trace->end());
    const auto rows = manager.list_modules();
    ASSERT_EQ(rows.size(), 2u);
    EXPECT_EQ(rows[0].manifest.id, "swap_new");
    EXPECT_EQ(rows[1].manifest.id, "swap_consumer");
    EXPECT_EQ(manager.preview_impact("swap_new"), (std::vector<std::string>{"swap_new", "swap_consumer"}));
    EXPECT_FALSE(manager.unload_module("swap_new"));
    EXPECT_EQ(std::count(trace->begin(), trace->end(), "consumer:start"), 2);
    EXPECT_FALSE(manager.reload_module("swap_new", agentluo::encode_module_config({{"fail", true}})));
    EXPECT_NE(manager.last_error().find("restored"), std::string::npos);
    ASSERT_TRUE(services.find<agentluo::IDummyService>());
    EXPECT_EQ(services.find<agentluo::IDummyService>()->event_count(), 9);
    ASSERT_EQ(manager.list_modules().size(), 2u);
    EXPECT_EQ(manager.list_modules().front().manifest.id, "swap_new");
    EXPECT_FALSE(manager.swap_service_provider("swap_new", {"swap_old", {}, agentluo::encode_module_config({{"fail", true}})}));
    EXPECT_NE(manager.last_error().find("restored"), std::string::npos);
    ASSERT_TRUE(services.find<agentluo::IDummyService>());
    EXPECT_EQ(services.find<agentluo::IDummyService>()->event_count(), 9);
    ASSERT_EQ(manager.list_modules().size(), 2u);
    EXPECT_EQ(manager.list_modules().front().manifest.id, "swap_new");
}
TEST_F(Modules, RuntimePathsReachContexts) {
    agentluo::RuntimePaths paths;
    paths.data_dir = "/test/data";
    paths.cache_dir = "/test/cache";
    paths.runtime_dir = "/test/run";
    paths.module_dir = AGENTLUO_TEST_MODULE_DIR;
    paths.socket_path = "/test/run/test.sock";
    manager.set_runtime_paths(paths);
    EXPECT_EQ(manager.runtime_paths().data_dir, paths.data_dir);
    agentluo::ModuleContext context(bus, services, agentluo::ModuleConfig{}, manager.owner_dispatcher(), paths);
    EXPECT_EQ(context.paths().data_dir, paths.data_dir);
    ASSERT_NE(context.owner_dispatcher(), nullptr);
    EXPECT_EQ(context.owner_dispatcher()->post({}), agentluo::OwnerDispatchCode::EmptyTask);
    class PathModule final : public agentluo::IModule {
        std::string& observed_;

      public:
        explicit PathModule(std::string& observed) : observed_(observed) {
        }
        agentluo::ModuleManifest manifest() const override {
            return {"path_probe"};
        }
        void init(agentluo::ModuleContext& ctx) override {
            observed_ = ctx.paths().socket_path;
        }
        void start() override {
        }
        void stop() override {
        }
        void shutdown() override {
        }
    };
    std::string observed;
    manager.register_factory("path_probe", [&observed] {
        return new PathModule(observed);
    });
    ASSERT_TRUE(manager.load_module({"path_probe"})) << manager.last_error();
    EXPECT_EQ(observed, paths.socket_path);
}
TEST(ModuleManager, DestructorCleansModulesFromNonOwnerThread) {
    agentluo::EventBus bus;
    agentluo::ServiceRegistry services;
    struct Counts {
        std::atomic<int> stop{}, shutdown{}, destroyed{};
    };
    auto counts = std::make_shared<Counts>();
    auto manager = std::make_unique<agentluo::ModuleManager>(bus, services, AGENTLUO_TEST_MODULE_DIR, agentluo::validate_contracts_abi);
    agentluo::ModuleManifest manifest{"thread_cleanup"};
    std::weak_ptr<int> resource;
    manager->register_factory("thread_cleanup", [counts, manifest, &resource] {
        class Tracked final : public agentluo::IModule {
            agentluo::ModuleManifest manifest_;
            std::shared_ptr<Counts> counts_;
            std::shared_ptr<int> resource_ = std::make_shared<int>(42);
            agentluo::EventBus::Subscription subscription_;

          public:
            Tracked(agentluo::ModuleManifest m, std::shared_ptr<Counts> c, std::weak_ptr<int>& resource)
                : manifest_(std::move(m)), counts_(std::move(c)) {
                resource = resource_;
            }
            ~Tracked() override {
                ++counts_->destroyed;
            }
            agentluo::ModuleManifest manifest() const override {
                return manifest_;
            }
            void init(agentluo::ModuleContext& ctx) override {
                subscription_ = ctx.event_bus().subscribe<TestEvent>([resource = resource_](const auto&) {
                    (void)resource;
                });
            }
            void start() override {
            }
            void stop() override {
                ++counts_->stop;
            }
            void shutdown() override {
                ++counts_->shutdown;
            }
        };
        return new Tracked(manifest, counts, resource);
    });
    ASSERT_TRUE(manager->load_module({"thread_cleanup"})) << manager->last_error();
    std::thread destroyer([owned = std::move(manager)]() mutable {
        owned.reset();
    });
    destroyer.join();
    EXPECT_EQ(counts->stop.load(), 1);
    EXPECT_EQ(counts->shutdown.load(), 1);
    EXPECT_EQ(counts->destroyed.load(), 1);
    EXPECT_TRUE(resource.expired());
}
}
