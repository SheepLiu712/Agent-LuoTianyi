#include "idle_backlight_controller.hpp"
#include <algorithm>
#include <chrono>
#include <cmath>
#include <filesystem>
#include <fstream>
#include <functional>
#include <limits>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#if defined(__linux__)
#include <fcntl.h>
#include <unistd.h>
#endif

namespace agentluo::display {
namespace {
constexpr int kScreenOffFrameMs = 2000;
bool can_write(const std::filesystem::path& path) {
#if defined(__linux__)
    const int descriptor = ::open(path.c_str(), O_WRONLY | O_CLOEXEC);
    if (descriptor < 0)
        return false;
    ::close(descriptor);
    return true;
#else
    std::fstream writable(path, std::ios::in | std::ios::out);
    return static_cast<bool>(writable);
#endif
}
}
DisplayIdlePolicy::DisplayIdlePolicy(const Json& config, Now now)
    : now_(std::move(now)), last_input_(now_()), last_frame_(last_input_),
      dim_after_seconds_(config.value("dim_after_seconds", 60.0)),
      screen_off_after_seconds_(config.value("screen_off_after_seconds", 0.0)),
      idle_frame_ms_(config.value("idle_frame_ms", 100)) {
    if (!std::isfinite(dim_after_seconds_) || dim_after_seconds_ < 0 || !std::isfinite(screen_off_after_seconds_) ||
        screen_off_after_seconds_ < 0 || idle_frame_ms_ < kActiveFrameMs || idle_frame_ms_ > 1000)
        throw std::invalid_argument("invalid idle timeout or frame interval (16..1000ms)");
}
void DisplayIdlePolicy::note_input() {
    last_input_ = now_();
    mode_ = Mode::Active;
}
void DisplayIdlePolicy::update() {
    const auto elapsed = std::chrono::duration<double>(now_() - last_input_).count();
    if (screen_off_after_seconds_ > 0 && elapsed >= screen_off_after_seconds_)
        mode_ = Mode::ScreenOff;
    else
        mode_ = elapsed >= dim_after_seconds_ ? Mode::Dim : Mode::Active;
}
int DisplayIdlePolicy::frame_ms() const {
    if (mode_ == Mode::ScreenOff)
        return kScreenOffFrameMs;
    return active() ? kActiveFrameMs : idle_frame_ms_;
}
bool DisplayIdlePolicy::frame_due() const {
    return !drew_ || active() || now_() - last_frame_ >= std::chrono::milliseconds(frame_ms());
}
void DisplayIdlePolicy::did_draw() {
    last_frame_ = now_();
    drew_ = true;
}
Json DisplayIdlePolicy::status() const {
    const auto last = std::chrono::duration_cast<std::chrono::milliseconds>(last_input_.time_since_epoch()).count();
    return {{"active", active()},
            {"frame_ms", frame_ms()},
            {"last_input_ms", last},
            {"idle_after_seconds", dim_after_seconds_},
            {"idle_frame_ms", idle_frame_ms_},
            {"dim_after_seconds", dim_after_seconds_},
            {"screen_off_after_seconds", screen_off_after_seconds_},
            {"screen_off", mode_ == Mode::ScreenOff}};
}
BacklightControl::BacklightControl(const std::filesystem::path& root) {
    std::error_code error;
    std::vector<std::filesystem::path> devices;
    for (std::filesystem::directory_iterator iterator(root, error), end; !error && iterator != end;
         iterator.increment(error))
        devices.push_back(iterator->path());
    std::sort(devices.begin(), devices.end());
    for (const auto& device : devices) {
        int maximum{}, value{};
        std::ifstream limit(device / "max_brightness"), current(device / "brightness");
        if (!(limit >> maximum) || maximum <= 0 || !(current >> value) || value < 0 || value > maximum)
            continue;
        if (!can_write(device / "brightness"))
            continue;
        brightness_ = device / "brightness";
        maximum_ = maximum;
        value_ = value;
        available_ = true;
        error_.clear();
        break;
    }
}
bool BacklightControl::set_brightness(int value) {
    if (brightness_.empty()) {
        error_ = "backlight unavailable";
        return false;
    }
    if (value < 0 || value > maximum_) {
        error_ = "brightness outside device range";
        return false;
    }
    bool wrote = false;
#if defined(__linux__)
    const int descriptor = ::open(brightness_.c_str(), O_WRONLY | O_CLOEXEC);
    if (descriptor >= 0) {
        const auto text = std::to_string(value) + "\n";
        const auto count = ::write(descriptor, text.data(), text.size());
        wrote = count == static_cast<ssize_t>(text.size());
        ::close(descriptor);
    }
#else
    std::fstream output(brightness_, std::ios::in | std::ios::out);
    if (output) {
        output << value << '\n';
        output.flush();
        output.close();
        wrote = static_cast<bool>(output);
    }
#endif
    int actual{};
    std::ifstream current(brightness_);
    if (!wrote || !(current >> actual) || actual < 0 || actual > maximum_) {
        available_ = false;
        error_ = "backlight write or readback failed";
        return false;
    }
    available_ = true;
    value_ = actual;
    if (actual != value) {
        error_ = "backlight readback differs from requested value";
        return false;
    }
    error_.clear();
    return true;
}
std::optional<int> BacklightControl::current_brightness() {
    int current{};
    if (!(std::ifstream(brightness_) >> current) || current < 0 || current > maximum_) {
        available_ = false;
        error_ = "backlight read failed";
        return {};
    }
    available_ = true;
    value_ = current;
    return current;
}
Json BacklightControl::status() const {
    return {{"brightness_available", available_},
            {"brightness", available_ ? Json(value_) : Json(nullptr)},
            {"max_brightness", available_ ? Json(maximum_) : Json(nullptr)},
            {"brightness_error", error_}};
}

IdleBacklightController::IdleBacklightController(const Json& config, DisplayIdlePolicy::Now now)
    : policy_(config, std::move(now)), device_(config.value("backlight_root", "/sys/class/backlight")),
      standby_brightness_(0) {
    if (config.contains("standby_brightness")) {
        const auto& value = config.at("standby_brightness");
        if (!value.is_number_integer() || value.get<double>() < 0 ||
            value.get<double>() > std::numeric_limits<int>::max())
            throw std::invalid_argument("standby_brightness must be a nonnegative integer");
        standby_brightness_ = value.get<int>();
    }
}
bool IdleBacklightController::update() {
    const auto previous = policy_.mode();
    policy_.update();
    if (previous == policy_.mode() || policy_.mode() != DisplayIdlePolicy::Mode::ScreenOff)
        return true;
    if (!saved_brightness_)
        saved_brightness_ = device_.current_brightness();
    return saved_brightness_ && device_.set_brightness(std::min(standby_brightness_, *saved_brightness_));
}
bool IdleBacklightController::wake() {
    policy_.note_input();
    if (saved_brightness_ && !device_.set_brightness(*saved_brightness_))
        return false;
    saved_brightness_.reset();
    return true;
}
bool IdleBacklightController::set_brightness(int value) {
    if (!device_.set_brightness(value))
        return false;
    saved_brightness_.reset();
    policy_.note_input();
    return true;
}
Json IdleBacklightController::status() const {
    auto result = policy_.status();
    result.update(device_.status());
    result["saved_brightness"] = saved_brightness_ ? Json(*saved_brightness_) : Json(nullptr);
    result["standby_brightness"] = standby_brightness_;
    return result;
}
} // namespace agentluo::display
