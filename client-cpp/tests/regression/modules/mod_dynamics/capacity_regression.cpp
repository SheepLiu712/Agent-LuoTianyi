/**
 * 依赖实际动态实现，回归 DTO 分页边界、入队前校验和含 future 的字节准入。
 */
#include <stdexcept>
#include <agentluo/contracts/dynamics.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <string>
#include <utility>
#include "module.cpp"
#include <gtest/gtest.h>

namespace {
using namespace agentluo;
using namespace agentluo::dynamics_detail;

TEST(DynamicsCapacity, BoundedDtoKeepsDataAndRejectsOversizedContentAndPages) {
    auto item = Json{{"id", "post"}, {"content", "text"}, {"extra", "preserved"}, {"timestamp", 1.0}};
    auto converted = post_item(item);
    EXPECT_EQ(converted.content, "text");
    EXPECT_EQ(converted.data.at("extra").get<std::string>(), "preserved");
    item["content"] = std::string(kContentBytes + 1, 'x');
    EXPECT_THROW(post_item(std::move(item)), std::length_error);
    Json page = {{"items", Json::array()}};
    for (std::size_t index = 0; index <= kMaximumPageLimit; ++index)
        page["items"].push_back({{"id", "post"}});
    EXPECT_THROW(checked_page(std::move(page)), std::length_error);
}

TEST(DynamicsCapacity, LargeRequestsRejectedBeforeWorkerCanUseMissingAuth) {
    EventBus events;
    Dynamics service({}, std::make_shared<auth_session::State>(), events, Json::object());
    EXPECT_THROW(service.create_dynamic(std::string(kContentBytes + 1, 'x')).get(), std::length_error);
    EXPECT_THROW(service.list_dynamics(20, std::string(kIdentifierBytes + 1, 'x')).get(),
                 std::length_error);
    EXPECT_THROW(service.mark_read(Json{{"cursor", std::string(5000, 'x')}}).get(), std::length_error);
    Json retained_array = Json::array();
    retained_array.get_ref<Json::array_t&>().reserve(4096);
    EXPECT_THROW(service.mark_read(std::move(retained_array)).get(), std::length_error);
}

TEST(DynamicsCapacity, WorkingAndCompletedResultReservationsHaveTotalBound) {
    ByteBudget budget(kTotalWorkingBytes);
    auto acquire = [&](std::size_t payload) {
        return std::make_shared<ByteLease>(reserve_request(budget, payload));
    };
    auto first = acquire(kContentBytes);
    auto second = acquire(kContentBytes);
    EXPECT_THROW(acquire(0), std::length_error);
    auto retained = first;
    first.reset();
    EXPECT_THROW(acquire(0), std::length_error);
    retained.reset();
    EXPECT_NO_THROW(acquire(0));
}
} // 匿名命名空间
