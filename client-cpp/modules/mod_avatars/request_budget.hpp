#pragma once
#include "limits.hpp"
#include <agentluo/support/byte_budget.hpp>
#include <memory>

namespace agentluo::avatars_detail {
class Budget {
    // 常驻快照预留一份，完成后仅保留 future 的结果额度。
    ByteBudget working_{kTotalWorkingBytes - kMaximumAvatarResponseBytes};

  public:
    using Lease = ByteLease;
    std::shared_ptr<Lease> acquire(std::size_t payload) const {
        if (payload > kTotalWorkingBytes - kTaskWorkingBytes)
            throw http::CapacityError("avatar request working set limit exceeded");
        try {
            return std::make_shared<Lease>(working_.acquire(kTaskWorkingBytes + payload));
        } catch (const std::length_error&) {
            throw http::CapacityError("avatar total working set limit exceeded");
        }
    }
};
} // namespace agentluo::avatars_detail
