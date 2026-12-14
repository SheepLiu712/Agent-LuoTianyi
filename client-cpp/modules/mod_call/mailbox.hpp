/**
 * Call's bounded ingress. Producers never wait for the consumer or invoke services
 * under this lock; one long-lived ServiceExecutor task drains the mailbox.
 */
#pragma once
#include <agentluo/contracts/audio.hpp>
#include <agentluo/support/auth/session.hpp>
#include <charconv>
#include <chrono>
#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <map>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <system_error>
#include <utility>

namespace agentluo::call::detail {
inline std::optional<std::uint32_t> completion_id(std::string_view id) noexcept {
    if (!id.starts_with("call:"))
        return {};
    id.remove_prefix(5);
    std::uint32_t stream{};
    const auto [end, error] = std::from_chars(id.data(), id.data() + id.size(), stream);
    if (error != std::errc{} || end != id.data() + id.size() || !stream)
        return {};
    return stream;
}

class Mailbox {
  public:
    static constexpr std::size_t kNetworkCount = 1024;
    static constexpr std::size_t kNetworkBytes = 4 * 1024 * 1024;
    static constexpr std::size_t kCompletionCount = 8192;
    static constexpr std::size_t kControlCount = 16;
    static constexpr std::size_t kControlBytes = 64 * 1024;
    static constexpr std::size_t kHangupBytes = 1024;
    enum class Kind {
        SwitchReady,
        SwitchFailed,
        Network,
        Completion,
        Timer,
        Disconnect,
        Control,
        Hangup,
        ControlOverflow,
        CompletionOverflow,
        UplinkError,
        Capture
    };
    enum class Action {
        Start,
        Resume,
        Mute,
        BargeIn
    };
    enum class Admission {
        Accepted,
        Ignored,
        Overflow
    };
    struct Work {
        Kind kind{};
        AudioPlaybackOutcome outcome{AudioPlaybackOutcome::Completed};
        std::chrono::steady_clock::time_point queued_at{};
        std::uint64_t generation{}, order{};
        std::uint32_t stream{};
        Action action{};
        bool value{}, binary{}, overflow{};
        std::string text;
        std::optional<auth_session::Snapshot> identity;
    };

  private:
    std::mutex mutex_;
    std::condition_variable ready_;
    bool stopped_{}, timer_{}, control_overflow_{}, completion_overflow_{};
    bool disconnect_{}, network_overflow_{}, network_turn_{}, sealed_{};
    unsigned control_burst_{};
    std::uint64_t generation_{}, next_order_{};
    std::optional<std::uint64_t> uplink_error_;
    std::optional<std::uint64_t> capture_ready_;
    std::deque<Work> network_, controls_;
    std::size_t network_bytes_{}, control_bytes_{};
    std::map<std::uint32_t, AudioPlaybackOutcome> completions_;
    std::optional<Work> hangup_, switch_result_;

    bool pending() const {
        return stopped_ || timer_ || switch_result_ || control_overflow_ || completion_overflow_ || disconnect_ ||
               uplink_error_ || capture_ready_ || !network_.empty() || !controls_.empty() || !completions_.empty() ||
               hangup_;
    }
    static std::size_t control_cost(const Work& work) {
        auto cost = sizeof(Work) + work.text.size() + 1;
        if (work.identity) {
            for (const auto* text : {&work.identity->server,
                                     &work.identity->tokens.user_id,
                                     &work.identity->tokens.message_token,
                                     &work.identity->tokens.login_token}) {
                if (text->capacity() > kControlBytes || cost > kControlBytes - text->capacity())
                    return kControlBytes + 1;
                cost += text->capacity();
            }
        }
        return cost;
    }
    Work take_locked() {
        Work work;
        const bool other = timer_ || switch_result_ || control_overflow_ || completion_overflow_ || disconnect_ ||
                           uplink_error_ || capture_ready_ || !network_.empty() || !completions_.empty();
        // Preserve accepted control/hangup order. Later control traffic cannot
        // overtake a hangup, even when all ordinary control slots are occupied.
        if (hangup_ && (controls_.empty() || hangup_->order < controls_.front().order)) {
            work = std::move(*hangup_);
            hangup_.reset();
        } else if (!controls_.empty() && (control_burst_ < 4 || !other)) {
            control_bytes_ -= control_cost(controls_.front());
            work = std::move(controls_.front());
            controls_.pop_front();
            ++control_burst_;
        } else if (switch_result_) {
            work = std::move(*switch_result_);
            switch_result_.reset();
        } else if (completion_overflow_) {
            completion_overflow_ = false;
            work.kind = Kind::CompletionOverflow;
        } else if (uplink_error_) {
            work.kind = Kind::UplinkError;
            work.generation = *uplink_error_;
            uplink_error_.reset();
        } else if (timer_) {
            timer_ = false;
            work.kind = Kind::Timer;
        } else if (disconnect_ && network_.empty()) {
            work.kind = Kind::Disconnect;
            work.generation = generation_;
            work.overflow = network_overflow_;
            // Keep ingress sealed until begin_connection(), including after the
            // notification is consumed. Nothing beyond a dropped frame is ACKed.
            disconnect_ = false;
        } else if (!completions_.empty() && (!network_turn_ || network_.empty())) {
            work.kind = Kind::Completion;
            work.stream = completions_.begin()->first;
            work.outcome = completions_.begin()->second;
            completions_.erase(completions_.begin());
            network_turn_ = true;
        } else if (capture_ready_ && (!network_turn_ || network_.empty())) {
            work.kind = Kind::Capture;
            work.generation = *capture_ready_;
            capture_ready_.reset();
            network_turn_ = true;
        } else if (!network_.empty()) {
            network_bytes_ -= network_.front().text.size();
            work = std::move(network_.front());
            network_.pop_front();
            network_turn_ = false;
        } else {
            control_overflow_ = false;
            work.kind = Kind::ControlOverflow;
        }
        if (work.kind != Kind::Control)
            control_burst_ = 0;
        return work;
    }

  public:
    void begin_connection(std::uint64_t generation) {
        std::deque<Work> discarded;
        {
            std::lock_guard lock(mutex_);
            generation_ = generation;
            switch_result_.reset();
            network_.swap(discarded);
            network_bytes_ = 0;
            disconnect_ = network_overflow_ = sealed_ = false;
            uplink_error_.reset();
            capture_ready_.reset();
        }
    }
    void switch_result(std::uint64_t generation, bool ready) noexcept {
        {
            std::lock_guard lock(mutex_);
            if (stopped_ || generation != generation_)
                return;
            auto& result = switch_result_.emplace();
            result.kind = ready ? Kind::SwitchReady : Kind::SwitchFailed;
            result.generation = generation;
        }
        ready_.notify_one();
    }
    void clear_completions() {
        std::map<std::uint32_t, AudioPlaybackOutcome> discarded;
        {
            std::lock_guard lock(mutex_);
            completions_.swap(discarded);
            completion_overflow_ = false;
        }
    }
    Admission network(std::uint64_t generation, std::string_view wire, bool binary) noexcept {
        Admission admission = Admission::Accepted;
        {
            std::lock_guard lock(mutex_);
            if (stopped_ || generation != generation_ || sealed_)
                return Admission::Ignored;
            if (network_.size() >= kNetworkCount || wire.size() > kNetworkBytes - network_bytes_)
                admission = Admission::Overflow;
            else {
                try {
                    Work work;
                    work.kind = Kind::Network;
                    work.generation = generation;
                    work.binary = binary;
                    work.text = wire;
                    network_.push_back(std::move(work));
                    network_bytes_ += wire.size();
                } catch (...) {
                    admission = Admission::Overflow;
                }
            }
            if (admission == Admission::Overflow)
                disconnect_ = network_overflow_ = sealed_ = true;
        }
        ready_.notify_one();
        return admission;
    }
    void disconnected(std::uint64_t generation, bool overflow = false) noexcept {
        {
            std::lock_guard lock(mutex_);
            if (stopped_ || generation != generation_)
                return;
            // Duplicate Close/Error callbacks need only one notification.
            if (sealed_ && !overflow)
                return;
            disconnect_ = sealed_ = true;
            network_overflow_ = network_overflow_ || overflow;
        }
        ready_.notify_one();
    }
    bool completion(std::uint32_t stream, AudioPlaybackOutcome outcome = AudioPlaybackOutcome::Completed) noexcept {
        bool accepted = true;
        {
            std::lock_guard lock(mutex_);
            if (stopped_ || !stream)
                return false;
            if (auto pending = completions_.find(stream); pending != completions_.end()) {
                // A cancellation or device failure supersedes a queued completion.
                if (pending->second == AudioPlaybackOutcome::Completed || outcome == AudioPlaybackOutcome::Failed)
                    pending->second = outcome;
                return true;
            }
            if (completions_.size() >= kCompletionCount)
                accepted = false;
            else {
                try {
                    completions_.emplace(stream, outcome);
                } catch (...) {
                    accepted = false;
                }
            }
            if (!accepted)
                completion_overflow_ = true;
        }
        ready_.notify_one();
        return accepted;
    }
    void tick() noexcept {
        {
            std::lock_guard lock(mutex_);
            if (stopped_)
                return;
            timer_ = true;
        }
        ready_.notify_one();
    }
    void uplink_error(std::uint64_t generation) noexcept {
        {
            std::lock_guard lock(mutex_);
            if (stopped_ || generation != generation_)
                return;
            uplink_error_ = generation;
        }
        ready_.notify_one();
    }
    void capture_ready(std::uint64_t generation) noexcept {
        {
            std::lock_guard lock(mutex_);
            if (stopped_ || generation != generation_)
                return;
            capture_ready_ = generation;
        }
        ready_.notify_one();
    }
    bool control(Action action,
                 std::string_view text = {},
                 bool value = false,
                 std::optional<auth_session::Snapshot> identity = {}) noexcept {
        bool accepted = false;
        {
            std::lock_guard lock(mutex_);
            if (stopped_)
                return false;
            if (controls_.size() < kControlCount && text.size() < kControlBytes &&
                sizeof(Work) + text.size() + 1 <= kControlBytes - control_bytes_) {
                try {
                    Work work;
                    work.kind = Kind::Control;
                    work.queued_at = std::chrono::steady_clock::now();
                    work.action = action;
                    work.text = text;
                    work.value = value;
                    work.identity = std::move(identity);
                    work.order = ++next_order_;
                    const auto cost = control_cost(work);
                    if (cost <= kControlBytes - control_bytes_) {
                        controls_.push_back(std::move(work));
                        control_bytes_ += control_cost(controls_.back());
                        accepted = true;
                    }
                } catch (...) {
                }
            }
            if (!accepted)
                control_overflow_ = true;
        }
        ready_.notify_one();
        return accepted;
    }
    void hangup(std::string_view reason, std::optional<auth_session::Snapshot> identity = {}) noexcept {
        {
            std::lock_guard lock(mutex_);
            if (stopped_ || hangup_)
                return;
            Work work;
            work.kind = Kind::Hangup;
            work.order = ++next_order_;
            try {
                work.text = reason.substr(0, kHangupBytes);
                work.identity = std::move(identity);
            } catch (...) {
                // The independent hangup flag survives allocation failure too.
            }
            hangup_ = std::move(work);
        }
        ready_.notify_one();
    }
    std::optional<Work> wait() {
        std::unique_lock lock(mutex_);
        ready_.wait(lock, [&] {
            return pending();
        });
        if (stopped_)
            return {};
        return take_locked();
    }
    std::optional<Work> try_take() {
        std::lock_guard lock(mutex_);
        if (stopped_ || !pending())
            return {};
        return take_locked();
    }
    void stop() noexcept {
        std::deque<Work> network, controls;
        std::map<std::uint32_t, AudioPlaybackOutcome> completions;
        std::optional<Work> hangup;
        {
            std::lock_guard lock(mutex_);
            stopped_ = true;
            network.swap(network_);
            controls.swap(controls_);
            completions.swap(completions_);
            hangup.swap(hangup_);
            network_bytes_ = control_bytes_ = 0;
        }
        ready_.notify_all();
    }
};
} // namespace agentluo::call::detail
