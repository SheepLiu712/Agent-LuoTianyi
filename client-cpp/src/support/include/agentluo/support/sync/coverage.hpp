#pragma once
#include <algorithm>
#include <cstdint>
#include <optional>
#include <utility>
#include <vector>

namespace agentluo::sync_contract {
// Canonical coverage is sorted, disjoint and uses (after, through] bounds.
using Range = std::pair<std::int64_t, std::int64_t>;
using Coverage = std::vector<Range>;

inline Coverage merge_coverage(Coverage ranges, Range added) {
    if (added.first >= added.second)
        return ranges;
    auto first = std::lower_bound(ranges.begin(), ranges.end(), added.first, [](Range range, auto lo) {
        return range.second < lo;
    });
    auto last = first;
    while (last != ranges.end() && last->first <= added.second) {
        added.first = std::min(added.first, last->first);
        added.second = std::max(added.second, last->second);
        ++last;
    }
    ranges.insert(ranges.erase(first, last), added);
    return ranges;
}
inline std::optional<Range> find_coverage_gap(const Coverage& ranges, std::int64_t after, std::int64_t through) {
    for (auto it = ranges.rbegin(); it != ranges.rend() && through > after; ++it) {
        if (it->first >= through)
            continue;
        if (it->second < through)
            return Range{std::max(after, it->second), through};
        through = it->first;
    }
    if (through > after)
        return Range{after, through};
    return std::nullopt;
}
inline bool is_range_covered(const Coverage& ranges, std::int64_t after, std::int64_t through) {
    return !find_coverage_gap(ranges, after, through);
}
inline Coverage subtract_coverage(const Coverage& ranges, Range removed) {
    Coverage kept;
    for (auto [lo, hi] : ranges) {
        if (removed.first >= removed.second || hi <= removed.first || lo >= removed.second) {
            kept.emplace_back(lo, hi);
            continue;
        }
        if (lo < removed.first)
            kept.emplace_back(lo, removed.first);
        if (hi > removed.second)
            kept.emplace_back(removed.second, hi);
    }
    return kept;
}
} // namespace agentluo::sync_contract
