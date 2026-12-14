#pragma once
#include <agentluo/contracts/json.hpp>
#include <chrono>
#include <filesystem>
#include <functional>
#include <optional>

namespace agentluo::display {
class DisplayIdlePolicy {
  public:
    using Clock = std::chrono::steady_clock;
    using Now = std::function<Clock::time_point()>;
    enum class Mode {
        Active,
        Dim,
        ScreenOff
    };
    static constexpr int kActiveFrameMs = 16;
    explicit DisplayIdlePolicy(const Json& config, Now now = Clock::now);
    void note_input();
    void update();
    Mode mode() const {
        return mode_;
    }
    bool active() const {
        return mode_ == Mode::Active;
    }
    int frame_ms() const;
    bool frame_due() const;
    void did_draw();
    Json status() const;

  private:
    Now now_;
    Clock::time_point last_input_, last_frame_;
    double dim_after_seconds_, screen_off_after_seconds_;
    int idle_frame_ms_;
    Mode mode_{Mode::Active};
    bool drew_{};
};
class BacklightControl {
    std::filesystem::path brightness_;
    int maximum_{}, value_{};
    bool available_{};
    std::string error_{"backlight unavailable"};

  public:
    explicit BacklightControl(const std::filesystem::path& root);
    bool set_brightness(int value);
    std::optional<int> current_brightness();
    Json status() const;
    const std::string& error() const {
        return error_;
    }
};

class IdleBacklightController {
    DisplayIdlePolicy policy_;
    BacklightControl device_;
    int standby_brightness_;
    std::optional<int> saved_brightness_;

  public:
    IdleBacklightController(const Json& config, DisplayIdlePolicy::Now now);
    const DisplayIdlePolicy& policy() const {
        return policy_;
    }
    void did_draw() {
        policy_.did_draw();
    }
    bool update();
    bool wake();
    bool pending_restore() const {
        return saved_brightness_.has_value();
    }
    bool set_brightness(int value);
    const std::string& error() const {
        return device_.error();
    }
    Json status() const;
};
} // namespace agentluo::display
