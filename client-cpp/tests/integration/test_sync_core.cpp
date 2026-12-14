#include "sync_config.hpp"
#include <gtest/gtest.h>

namespace {
using namespace agentluo;
using namespace agentluo::sync_contract;

TEST(SyncCore, UnixSecondsAndUtcCalendarDates) {
    EXPECT_DOUBLE_EQ(message_time(42.125), 42.125);
    EXPECT_DOUBLE_EQ(message_time("1970-01-01 00:00:01.000001"), 1.000001);
    EXPECT_DOUBLE_EQ(message_time("2000-02-29T00:00:00Z"), 951782400);
    EXPECT_DOUBLE_EQ(message_time("1970-01-01T00:00:00-01:30"), 5400);
    EXPECT_DOUBLE_EQ(message_time("1970-01-01T01:30:00.05+01:30"), 0.05);
    for (auto text : {"2100-02-29 12:00:00", "2024-04-31 00:00:00", "2024-01-01T00:00:00.",
                      "2024-01-01T00:00:00.0000000", "2024-01-01T00:00:00+24:00", "2024-01-01T24:00:00",
                      "2024-01-01T00:00:00Zextra", "2024-01-01T00:00:00+00:60"})
        EXPECT_THROW(message_time(text), std::invalid_argument) << text;
    EXPECT_THROW(message_time(-1), std::invalid_argument);
}
TEST(SyncCore, CoverageUsesOpenLowerClosedUpperBounds) {
    const Coverage ranges{{0, 2}, {5, 9}, {14, 15}};
    EXPECT_EQ(find_coverage_gap(ranges, 0, 15), (Range{9, 14}));
    EXPECT_EQ(find_coverage_gap(ranges, 4, 8), (Range{4, 5}));
    EXPECT_TRUE(is_range_covered(ranges, 5, 9));
    EXPECT_FALSE(is_range_covered(ranges, 4, 9));
    EXPECT_EQ(merge_coverage(ranges, {2, 14}), (Coverage{{0, 15}}));
    EXPECT_EQ(subtract_coverage(ranges, {6, 7}), (Coverage{{0, 2}, {5, 6}, {7, 9}, {14, 15}}));
    EXPECT_EQ(subtract_coverage(ranges, {1, 15}), (Coverage{{0, 1}}));
}
TEST(SyncCore, RejectsInvalidStateAndPaginationProofs) {
    Json state{{"character_id", "c"}, {"user_id", "u"}, {"history_epoch", "e"}, {"latest_index", 5}};
    EXPECT_THROW(validate_history_state(state, "other"), std::runtime_error);
    EXPECT_THROW(validate_history_state(state, "c", "e", 6), std::runtime_error);
    EXPECT_NO_THROW(validate_history_state(state, "c", "previous", 6));
    state["latest_index"] = -1;
    EXPECT_THROW(validate_history_state(state, "c"), std::invalid_argument);
    Json page{{"history_epoch", "e"}, {"covered_range", {{"after_index", 0}, {"through_index", 5}}},
              {"items", Json::array({{{"uuid", "a"}, {"timestamp", 1}, {"index", 2}},
                                     {{"uuid", "b"}, {"timestamp", 2}, {"index", 5}}})}};
    auto validate = [](const Json& value) { return validate_history_page(value, "e", {0, 5}, 2); };
    EXPECT_EQ(validate(page), (Range{0, 5}));
    for (const auto& patch : {Json{{"protocol_version", 1}}, Json{{"snapshot_latest_index", 4}},
                              Json{{"has_more", true}}, Json{{"next_boundary", 1}}, Json{{"items", Json::object()}}}) {
        auto bad = page;
        bad.update(patch);
        EXPECT_THROW(validate(bad), std::runtime_error);
    }
    page["items"][1]["index"] = 1;
    EXPECT_THROW(validate(page), std::runtime_error);
    page["items"][1]["index"] = 5;
    page["items"][1]["uuid"] = "a";
    EXPECT_THROW(validate(page), std::runtime_error);
}
TEST(SyncCore, AccountScopeSeparatesComponents) {
    const sync_core::AccountScope a{"server", "ab", "c"}, b{"server", "a", "bc"};
    EXPECT_NE(a.key(), b.key());
}
} // namespace
