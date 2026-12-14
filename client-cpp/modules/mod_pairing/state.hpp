#pragma once

#include "qr.hpp"
#include "secrets.hpp"
#include <agentluo/contracts/json.hpp>
#include <algorithm>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <map>
#include <mutex>
#include <stdexcept>
#include <string>
#include <utility>

namespace agentluo::pairing_detail {
using Clock = std::chrono::steady_clock;
using namespace std::chrono_literals;
inline constexpr std::size_t kMaxSessions = 16;
inline constexpr int kMaxPairingAttempts = 5;
inline constexpr auto kAttemptWindowSeconds = 60s;
struct PairingError : std::runtime_error {
    int status_;
    PairingError(int status, const char* message) : std::runtime_error(message), status_(status) {
    }
};

class PairingState {
    mutable std::mutex mutex_;
    bool running_{};
    std::string url_, code_;
    PairingQr qr_;
    Clock::time_point code_deadline_{}, attempts_deadline_{};
    std::map<std::string, Clock::time_point> sessions_;
    int code_ttl_seconds_, session_ttl_seconds_, attempts_{};
    void rotate_code() {
        std::string next;
        do {
            next = new_code();
        } while (next == code_);
        code_ = std::move(next);
        code_deadline_ = Clock::now() + std::chrono::seconds(code_ttl_seconds_);
    }

    void expire_locked() {
        const auto now = Clock::now();
        if (running_ && now >= code_deadline_)
            rotate_code();
        std::erase_if(sessions_, [&](const auto& entry) {
            return now >= entry.second;
        });
        if (now >= attempts_deadline_) {
            attempts_ = 0;
            attempts_deadline_ = now + kAttemptWindowSeconds;
        }
    }

    bool authorized_locked(const std::string& token) const {
        bool found = false;
        for (const auto& [secret, deadline] : sessions_)
            found |= equal_secret(secret, token) && Clock::now() < deadline;
        return found;
    }

  public:
    PairingState(int code_ttl_seconds, int session_ttl_seconds)
        : code_ttl_seconds_(code_ttl_seconds), session_ttl_seconds_(session_ttl_seconds) {
    }

    void start() {
        std::lock_guard lock(mutex_);
        rotate_code();
        running_ = true;
    }

    void stop() {
        std::lock_guard lock(mutex_);
        running_ = false;
        sessions_.clear();
        code_.clear();
        url_.clear();
        qr_ = {};
    }

    void refresh_url(const std::string& url) {
        std::lock_guard lock(mutex_);
        if (!running_)
            return;
        expire_locked();
        if (url != url_) {
            auto next = url.empty() ? PairingQr{} : PairingQr::encode(url);
            url_ = url;
            qr_ = std::move(next);
        }
    }

    Json status() {
        std::lock_guard lock(mutex_);
        expire_locked();
        const auto remaining_seconds =
            std::chrono::duration_cast<std::chrono::seconds>(code_deadline_ - Clock::now()).count();
        return {{"running", running_},
                {"url", url_},
                {"qr", qr_.data_url},
                {"qr_size", qr_.matrix.size},
                {"qr_matrix", qr_.matrix.rows},
                {"code", running_ ? code_ : ""},
                {"paired", running_ && !sessions_.empty()},
                {"code_expires_in", running_ ? std::max<std::int64_t>(0, remaining_seconds) : 0}};
    }

    bool authorized(const std::string& token) {
        std::lock_guard lock(mutex_);
        expire_locked();
        return running_ && authorized_locked(token);
    }

    Json pair(const std::string& code, const std::string& previous) {
        std::lock_guard lock(mutex_);
        if (!running_)
            throw PairingError(503, "pairing service stopped");
        expire_locked();
        if (attempts_ >= kMaxPairingAttempts)
            throw PairingError(429, "pairing rate limit; retry after one minute");
        ++attempts_;
        if (!equal_secret(code, code_) || (!previous.empty() && !authorized_locked(previous)))
            throw PairingError(401, "invalid or expired pairing credentials");
        if (sessions_.size() >= kMaxSessions && previous.empty())
            throw PairingError(429, "pairing session limit");
        auto token = new_token();
        rotate_code();
        if (!previous.empty())
            sessions_.erase(previous);
        sessions_[token] = Clock::now() + std::chrono::seconds(session_ttl_seconds_);
        return {{"paired", true}, {"token", token}, {"token_type", "Bearer"}, {"expires_in", session_ttl_seconds_}};
    }
};

} // namespace agentluo::pairing_detail
