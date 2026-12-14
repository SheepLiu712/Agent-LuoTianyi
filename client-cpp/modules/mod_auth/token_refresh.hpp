#pragma once

#include "capacity.hpp"
#include <agentluo/contracts/auth.hpp>
#include <algorithm>
#include <chrono>
#include <deque>
#include <exception>
#include <future>
#include <optional>
#include <stdexcept>
#include <string>
#include <unordered_set>
#include <utility>

namespace agentluo::auth_detail {
// AuthService serializes history, active tokens and flight admission under the same lock.
class TokenRefresh {
    static constexpr std::size_t kMaxIssued = 256;
    std::deque<std::string> order_;
    std::unordered_set<std::string> issued_;
    std::shared_future<AuthTokens> flight_;

  public:
    void reset() {
        order_.clear();
        issued_.clear();
        flight_ = {};
    }

    void record(const std::string& active) {
        if (issued_.contains(active)) {
            // Reissuance makes even the oldest entry current again.
            const auto previous = std::find(order_.begin(), order_.end(), active);
            std::rotate(previous, previous + 1, order_.end());
            return;
        }
        order_.push_back(active);
        try {
            issued_.insert(active);
        } catch (...) {
            order_.pop_back();
            throw;
        }
        if (order_.size() > kMaxIssued) {
            issued_.erase(order_.front());
            order_.pop_front();
        }
    }

    template <class Rotate>
    std::shared_future<AuthTokens> request(const std::string& rejected, const std::optional<AuthTokens>& current,
                                           capacity::Executor& executor, Rotate rotate) {
        if (!rejected.empty() && (!current || current->message_token != rejected)) {
            if (!current || !issued_.contains(rejected)) {
                std::promise<AuthTokens> failed;
                failed.set_exception(std::make_exception_ptr(std::runtime_error("authentication identity changed")));
                return failed.get_future().share();
            }
            const auto bytes = capacity::add(
                capacity::add(capacity::string_bytes(current->login_token, capacity::kTokenBytes),
                              capacity::string_bytes(current->message_token, capacity::kTokenBytes)),
                capacity::string_bytes(current->user_id, capacity::kUsernameBytes));
            return executor.submit([snapshot = *current] { return snapshot; }, bytes).share();
        }
        if (!flight_.valid() || flight_.wait_for(std::chrono::seconds(0)) == std::future_status::ready)
            flight_ = executor.submit(std::move(rotate)).share();
        return flight_;
    }
};
} // namespace agentluo::auth_detail
