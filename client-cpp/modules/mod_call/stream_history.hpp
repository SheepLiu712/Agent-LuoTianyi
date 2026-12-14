/**
 * 依赖标准有序区间；压缩已结束的流编号，保留有界去重和旧流音频屏蔽。
 */
#pragma once
#include <cstddef>
#include <cstdint>
#include <deque>
#include <iterator>
#include <map>
#include <set>

namespace agentluo::call::detail {
class StreamHistory {
    static constexpr std::size_t kWindow = 8192;
    std::map<std::uint32_t, std::uint32_t> ranges_;
    std::deque<std::uint32_t> recent_;
    std::set<std::uint32_t> recent_ids_;

    void remember(std::uint32_t stream) {
        if (!recent_ids_.insert(stream).second)
            return;
        recent_.push_back(stream);
        if (recent_.size() > kWindow) {
            recent_ids_.erase(recent_.front());
            recent_.pop_front();
        }
    }

  public:
    bool contains(std::uint32_t stream) const {
        const auto next = ranges_.upper_bound(stream);
        return recent_ids_.contains(stream) || (next != ranges_.begin() && std::prev(next)->second >= stream);
    }
    void insert(std::uint32_t stream) {
        remember(stream);
        const auto upper = ranges_.upper_bound(stream);
        if (upper != ranges_.begin() && std::prev(upper)->second >= stream)
            return;
        auto next = ranges_.upper_bound(stream);
        auto from = stream;
        auto through = stream;
        if (next != ranges_.begin()) {
            const auto previous = std::prev(next);
            if (static_cast<std::uint64_t>(previous->second) + 1 == stream) {
                from = previous->first;
                ranges_.erase(previous);
            }
        }
        if (next != ranges_.end() && static_cast<std::uint64_t>(stream) + 1 == next->first) {
            through = next->second;
            ranges_.erase(next);
        }
        // 稀疏流号不要求单调；旧区间只保留近期编号，历史序号重放仍由接收游标过滤。
        if (ranges_.size() >= kWindow)
            ranges_.clear();
        ranges_.emplace(from, through);
    }
    void clear() {
        ranges_.clear();
        recent_.clear();
        recent_ids_.clear();
    }
    std::size_t size() const {
        return ranges_.size();
    }
};
} // 命名空间 agentluo::call::detail
