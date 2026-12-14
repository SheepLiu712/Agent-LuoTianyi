#include <agentluo/kernel/module_manager.hpp>
#include <gtest/gtest.h>
#include <atomic>
#include <future>
#include <thread>

namespace {
using namespace agentluo;
TEST(OwnerDispatcher, CrossThreadBoundIdentityAndOwnerExecution) {
    EventBus events;
    ServiceRegistry services;
    ModuleManager manager(events, services);
    std::shared_ptr<OwnerDispatcher> dispatcher;
    auto library = std::make_shared<int>(1);
    {
        ResourceScope scope({"bound", library});
        ModuleContext context(events, services, agentluo::ModuleConfig{}, manager.owner_dispatcher(), RuntimePaths{});
        dispatcher = context.owner_dispatcher();
    }
    const auto owner = std::this_thread::get_id();
    bool called = false;
    std::thread worker([&] {
        ResourceScope other({"other", {}});
        EXPECT_EQ(dispatcher->post([&] {
            EXPECT_EQ(std::this_thread::get_id(), owner);
            EXPECT_EQ(current_resource_identity().owner, "bound");
            EXPECT_EQ(current_resource_identity().library, library);
            called = true;
        }), OwnerDispatchCode::Accepted);
    });
    worker.join();
    EXPECT_FALSE(called);
    manager.tick_all(0);
    EXPECT_TRUE(called);
}
TEST(OwnerDispatcher, EmptyFullAndRetainedClosedHandle) {
    EventBus events;
    ServiceRegistry services;
    std::shared_ptr<OwnerDispatcher> retained;
    {
        ModuleManager manager(events, services);
        retained = manager.owner_dispatcher();
        EXPECT_EQ(retained->post({}), OwnerDispatchCode::EmptyTask);
        for (std::size_t index = 0; index < OwnerDispatcher::kQueueCapacity; ++index)
            ASSERT_EQ(retained->post([] {}), OwnerDispatchCode::Accepted);
        EXPECT_EQ(retained->post([] {}), OwnerDispatchCode::QueueFull);
        manager.tick_all(0);
        EXPECT_EQ(retained->post([] {}), OwnerDispatchCode::Accepted);
    }
    EXPECT_EQ(retained->post([] {}), OwnerDispatchCode::Closed);
}
struct ReenterOnDestroy {
    std::shared_ptr<OwnerDispatcher> dispatcher;
    std::atomic<unsigned>& destroyed;
    ~ReenterOnDestroy() {
        const auto code = dispatcher->post([] {});
        EXPECT_TRUE(code == OwnerDispatchCode::Accepted || code == OwnerDispatchCode::Closed);
        ++destroyed;
    }
};
TEST(OwnerDispatcher, CancellationAndConcurrentCloseDestroyCapturesOutsideLock) {
    EventBus events;
    ServiceRegistry services;
    auto manager = std::make_unique<ModuleManager>(events, services);
    auto dispatcher = manager->owner_dispatcher();
    std::atomic<unsigned> destroyed{};
    auto capture = std::shared_ptr<ReenterOnDestroy>(new ReenterOnDestroy{dispatcher, destroyed});
    ASSERT_EQ(dispatcher->post([capture] {}), OwnerDispatchCode::Accepted);
    capture.reset();
    manager->unload_all();
    EXPECT_EQ(destroyed.load(), 1u);
    std::atomic<bool> entered{};
    std::thread caller([&] {
        entered = true;
        while (dispatcher->post([] {}) != OwnerDispatchCode::Closed) {}
    });
    while (!entered.load())
        std::this_thread::yield();
    capture = std::shared_ptr<ReenterOnDestroy>(new ReenterOnDestroy{dispatcher, destroyed});
    // The queue may already be full; rejected captures must also be released outside the lock.
    (void)dispatcher->post([capture] {});
    capture.reset();
    manager.reset();
    caller.join();
    EXPECT_EQ(destroyed.load(), 2u);
    EXPECT_EQ(dispatcher->post([] {}), OwnerDispatchCode::Closed);
}
TEST(OwnerDispatcher, UnloadAllCancelsDetachedBatch) {
    EventBus events;
    ServiceRegistry services;
    ModuleManager manager(events, services);
    auto dispatcher = manager.owner_dispatcher();
    bool ran = false;
    ASSERT_EQ(dispatcher->post([&] { manager.unload_all(); }), OwnerDispatchCode::Accepted);
    ASSERT_EQ(dispatcher->post([&] { ran = true; }), OwnerDispatchCode::Accepted);
    manager.tick_all(0);
    EXPECT_FALSE(ran);
}
TEST(OwnerDispatcher, WakeOutsideQueueLockAndCancelOnlyRetiredInstance) {
    EventBus events;
    ServiceRegistry services;
    ModuleManager manager(events, services);
    std::shared_ptr<OwnerDispatcher> bound;
    struct Probe final : IModule {
        std::shared_ptr<OwnerDispatcher>& slot;
        explicit Probe(std::shared_ptr<OwnerDispatcher>& output) : slot(output) {}
        ModuleManifest manifest() const override { return {"probe"}; }
        void init(ModuleContext& context) override { slot = context.owner_dispatcher(); }
        void start() override {}
        void stop() override {}
        void shutdown() override {}
    };
    manager.register_factory("probe", [&] { return new Probe(bound); });
    ASSERT_TRUE(manager.load_module({"probe"}));
    const auto old = bound;
    unsigned wakes = 0;
    manager.set_owner_wake_callback([&] {
        EXPECT_TRUE(manager.has_tick_modules());
        ++wakes;
    });
    std::vector<int> trace;
    manager.post([&] { EXPECT_TRUE(manager.reload_module("probe")); });
    ASSERT_EQ(old->post([&] { trace.push_back(1); }), OwnerDispatchCode::Accepted);
    manager.post([&] { trace.push_back(2); });
    manager.tick_all(0);
    EXPECT_EQ(old->post([] {}), OwnerDispatchCode::Closed);
    ASSERT_EQ(bound->post([&] { trace.push_back(3); }), OwnerDispatchCode::Accepted);
    manager.tick_all(0);
    EXPECT_EQ(trace, (std::vector<int>{2, 3}));
    EXPECT_EQ(wakes, 4u);
}
}
