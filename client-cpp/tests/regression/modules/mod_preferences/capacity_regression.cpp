/**
 * 依赖实际偏好实现，回归复制前拒绝、深度限制和总工作集准入。
 */
#include <agentluo/contracts/json.hpp>
#include <future>
#include <stdexcept>
#include <string>
#include <utility>
#include "module.cpp"
#include "auth/test_auth.hpp"
#include <gtest/gtest.h>

namespace {
using namespace agentluo;
using namespace agentluo::preferences_detail;

TEST(PreferencesCapacity, OversizeAndDeepObjectsRejectedBeforeWorkerUse) {
    EventBus events;
    Preferences service({}, events, Json::object(), std::make_shared<auth_session::State>());
    const Json large = {{"relationship", std::string(kPreferenceBytes, 'x')}};
    std::future<void> rejected;
    ASSERT_NO_THROW(rejected = service.overwrite_preferences(large, true));
    EXPECT_THROW(rejected.get(), std::length_error);
    Json deep = Json::object();
    for (int depth = 0; depth < 20; ++depth)
        deep = Json{{"child", std::move(deep)}};
    EXPECT_THROW(json_bytes(deep), std::length_error);
    EXPECT_NO_THROW(json_bytes(Json{{"relationship", "friend"}}));
}

TEST(PreferencesCapacity, AdmissionIsRetainedByAllOwners) {
    ByteBudget budget(kTotalWorkingBytes);
    auto acquire = [&](std::size_t payload) {
        return std::make_shared<ByteLease>(reserve_request(budget, payload));
    };
    auto first = acquire(kPreferenceBytes);
    auto second = acquire(kPreferenceBytes);
    EXPECT_THROW(acquire(0), std::length_error);
    auto future_owner = first;
    first.reset();
    EXPECT_THROW(acquire(0), std::length_error);
    future_owner.reset();
    EXPECT_NO_THROW(acquire(0));
}

TEST(PreferencesCapacity, StoppedServiceRejectsEveryEntryPointSynchronouslyBeforeValidation) {
    EventBus events;
    Preferences service({}, events, Json::object(), std::make_shared<auth_session::State>());
    service.stop();
    EXPECT_THROW(service.fetch_preferences(), std::runtime_error);
    EXPECT_THROW(service.overwrite_preferences(Json::object(), true), std::runtime_error);
    EXPECT_THROW(service.overwrite_preferences(Json::array(), false), std::runtime_error);
    const Json large = {{"relationship", std::string(kPreferenceBytes, 'x')}};
    EXPECT_THROW(service.overwrite_preferences(large, true), std::runtime_error);
}

TEST(PreferencesCapacity, StoppedServiceRejectsBeforeExhaustedAdmission) {
    EventBus events;
    auto session = std::make_shared<auth_session::State>();
    auto auth = std::make_shared<auth_session::TestAuth>("http://127.0.0.1:1", session);
    auth->select("account-a");
    Preferences service(auth, events, Json::object(), session);
    // Worker validation fails before auth/network access; the completed futures retain both leases.
    auto first = service.overwrite_preferences({{"relationship", 42}}, true);
    first.wait();
    auto second = service.overwrite_preferences({{"relationship", 42}}, true);
    second.wait();
    std::future<Json> rejected;
    ASSERT_NO_THROW(rejected = service.fetch_preferences());
    EXPECT_THROW(rejected.get(), std::length_error);
    service.stop();
    EXPECT_THROW(service.fetch_preferences(), std::runtime_error);
    EXPECT_THROW(service.overwrite_preferences(Json::object(), true), std::runtime_error);
    EXPECT_THROW(first.get(), std::invalid_argument);
    EXPECT_THROW(second.get(), std::invalid_argument);
}

TEST(PreferencesCapacity, RejectedFutureRetainsModuleIdentityUntilReleased) {
    EventBus events;
    auto library = std::make_shared<int>(1);
    std::weak_ptr<int> lifetime = library;
    std::unique_ptr<Preferences> service;
    {
        ResourceScope scope({"preferences", library});
        service = std::make_unique<Preferences>(nullptr, events, Json::object(),
                                                 std::make_shared<auth_session::State>());
    }
    const Json large = {{"relationship", std::string(kPreferenceBytes, 'x')}};
    auto rejected = service->overwrite_preferences(large, true);
    service->stop();
    service.reset();
    library.reset();
    EXPECT_FALSE(lifetime.expired());
    EXPECT_THROW(rejected.get(), std::length_error);
    rejected = {};
    EXPECT_TRUE(lifetime.expired());
}
} // 匿名命名空间
