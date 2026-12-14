#include "display_host.hpp"
#include "input_translator.hpp"
#include <agentluo/contracts/system.hpp>
#include <cmath>
#include <limits>

namespace agentluo::display {
constexpr int kDefaultWidthPx = 1024;
constexpr int kDefaultHeightPx = 768;
constexpr int kMaxDimensionPx = 16384;
constexpr double kMaxFrameDeltaSeconds = 0.1;
void DisplayHost::owner_only() const {
    if (std::this_thread::get_id() != owner_)
        throw std::logic_error("display operations require the owner thread");
}

void DisplayHost::running() const {
    std::lock_guard lock(mutex_);
    if (stopped_)
        throw std::runtime_error("display stopped");
}

void DisplayHost::alert(const std::string& code, const std::string& message) {
    ResourceScope scope(identity_);
    events_.publish(SystemAlertEvent{"warning", code, message});
}

void DisplayHost::report_state(bool force) {
    Json state;
    {
        std::lock_guard lock(mutex_);
        if (stopped_ || (!force && reported_mode_ == idle_.policy().mode()))
            return;
        reported_mode_ = idle_.policy().mode();
        state = idle_.status();
        state["headless_test"] = headless_;
    }
    ResourceScope scope(identity_);
    events_.publish(SensorEvent{"display.state", std::move(state)});
}

std::string DisplayHost::note_input(bool force) {
    std::string error;
    {
        std::lock_guard lock(mutex_);
        force = force || idle_.pending_restore();
        if (!idle_.wake())
            error = idle_.error();
    }
    if (!error.empty())
        alert("DISPLAY_BACKLIGHT", error);
    report_state(force);
    return error;
}

bool DisplayHost::filter(const SDL_Event& event) {
    return dispatch(filters_, [&](const auto& invoke_callback) {
        try {
            return invoke_callback(&event);
        } catch (const std::exception& error) {
            alert("DISPLAY_FILTER", error.what());
        } catch (...) {
            alert("DISPLAY_FILTER", "unknown callback exception");
        }
        return false;
    });
}

bool DisplayHost::input(const DisplayInputEvent& event) {
    return dispatch(inputs_, [&](const auto& invoke_callback) {
        try {
            return invoke_callback(event);
        } catch (const std::exception& error) {
            alert("DISPLAY_INPUT", error.what());
        } catch (...) {
            alert("DISPLAY_INPUT", "unknown callback exception");
        }
        return false;
    });
}

DisplayHost::DisplayHost(ModuleContext& context, const agentluo::Json& config, DisplayIdlePolicy::Now now)
    : events_(context.event_bus()), headless_(config.value("headless_test", false)),
      transparent_(config.value("transparent", true)), width_(config.value("width", kDefaultWidthPx)),
      height_(config.value("height", kDefaultHeightPx)), idle_(config, std::move(now)) {
    if (width_ < 1 || height_ < 1 || width_ > kMaxDimensionPx || height_ > kMaxDimensionPx)
        throw std::invalid_argument("display dimensions must be 1..16384");
    try {
        if (!headless_)
            backend_.open(config, width_, height_);
    } catch (...) {
        release();
        throw;
    }
}

DisplayHost::~DisplayHost() {
    release();
}

void DisplayHost::process_event(const SDL_Event& event) {
    owner_only();
    {
        std::lock_guard lock(mutex_);
        if (stopped_)
            return;
    }
    if (is_activity(event))
        note_input();
    const bool captured = filter(event);
    const auto [width, height] = drawable_size();
    if (auto contact = contact_event(event, width, height, captured)) {
        ResourceScope scope(identity_);
        events_.publish(*contact);
    }
    if (captured)
        return;
    if (auto translated = translate(event, backend_.window(), width, height)) {
        if (translated->kind == DisplayInputEvent::Kind::WindowResize) {
            std::lock_guard lock(mutex_);
            width_ = translated->width;
            height_ = translated->height;
        }
        if (translated->kind == DisplayInputEvent::Kind::Quit)
            alert("DISPLAY_QUIT", "display window close requested");
        input(*translated);
    }
}

bool DisplayHost::dispatch_input(const DisplayInputEvent& event) {
    owner_only();
    {
        std::lock_guard lock(mutex_);
        if (stopped_)
            return false;
    }
    if (event.kind != DisplayInputEvent::Kind::PointerCancel && event.kind != DisplayInputEvent::Kind::Quit)
        note_input();
    return input(event);
}

void DisplayHost::poll_input() {
    owner_only();
    {
        std::lock_guard lock(mutex_);
        if (stopped_ || headless_)
            return;
    }
    SDL_Event event{};
    if (!SDL_PollEvent(&event))
        return;
    // 过滤器可能调用 ImGui/GL，空闲期间仅轮询输入时也须保持当前上下文。
    if (SDL_GL_MakeCurrent(backend_.window(), backend_.context()) != 0)
        throw std::runtime_error(SDL_GetError());
    do {
        process_event(event);
    } while (SDL_PollEvent(&event));
}

bool DisplayHost::set_brightness(int value) {
    bool succeeded;
    std::string error;
    {
        std::lock_guard lock(mutex_);
        if (stopped_)
            return false;
        succeeded = idle_.set_brightness(value);
        error = idle_.error();
    }
    if (!succeeded)
        alert("DISPLAY_BACKLIGHT", error);
    report_state(true);
    return succeeded;
}

void DisplayHost::control(const Json& payload) {
    owner_only();
    if (!payload.is_object())
        return;
    {
        std::lock_guard lock(mutex_);
        if (stopped_)
            return;
    }
    if (!payload.contains("action") || !payload["action"].is_string())
        return;
    const auto action = payload.value("action", std::string{});
    if (action == "poll_input") {
        poll_input();
        return;
    }
    if (action == "status") {
        report_state(true);
        return;
    }
    if (action == "wake") {
        const auto error = note_input(true);
        ResourceScope scope(identity_);
        events_.publish(SensorEvent{"display.control.result",
                                    {{"action", action}, {"ok", error.empty()}, {"error", error}}});
        return;
    }
    if (action != "set_brightness")
        return;
    bool succeeded = false;
    std::string error = "brightness value must be an integer in the device range";
    try {
        const auto& value = payload.at("value");
        if (value.is_number_integer()) {
            const auto number = value.get<double>();
            if (number >= 0 && number <= std::numeric_limits<int>::max()) {
                succeeded = set_brightness(value.get<int>());
                std::lock_guard lock(mutex_);
                error = idle_.error();
            }
        }
    } catch (const Json::exception&) {
    }
    ResourceScope scope(identity_);
    events_.publish(SensorEvent{"display.control.result",
                                {{"action", action}, {"ok", succeeded}, {"error", succeeded ? "" : error}}});
}

void DisplayHost::release() noexcept {
    {
        std::lock_guard lock(mutex_);
        if (stopped_)
            return;
        stopped_ = true;
        try {
            idle_.wake();
        } catch (...) {
            // Destruction must still release the window and callbacks.
        }
    }
    auto clear = [](auto& list) {
        for (auto& callback : list)
            callback->active_ = false;
        list.clear();
    };
    clear(layers_);
    clear(inputs_);
    clear(overlays_);
    clear(filters_);
    backend_.release();
}

DisplayCapabilities DisplayHost::capabilities() const {
    return {headless_ ? DisplayBackendType::Headless : DisplayBackendType::Sdl2,
            !headless_,
            !headless_,
            headless_,
            headless_ ? "headless" : "sdl2"};
}

std::pair<int, int> DisplayHost::drawable_size() const {
    std::lock_guard lock(mutex_);
    return {width_, height_};
}

void DisplayHost::set_transparent(bool value) {
    std::lock_guard lock(mutex_);
    if (!stopped_)
        transparent_ = value;
}

bool DisplayHost::is_transparent() const {
    std::lock_guard lock(mutex_);
    return transparent_;
}

void DisplayHost::register_render_layer(const std::string& id,
                                        int z_order,
                                        std::function<void(int, int, double)> invoke_callback) {
    owner_only();
    running();
    if (id.empty() || !invoke_callback)
        throw std::invalid_argument("layer requires id and callback");
    erase_callback(layers_, id);
    layers_.push_back(
        std::make_shared<Draw>(Draw{current_resource_identity(), id, std::move(invoke_callback), z_order}));
    std::stable_sort(layers_.begin(), layers_.end(), [](const auto& first, const auto& second) {
        return first->order_ < second->order_;
    });
}

void DisplayHost::unregister_render_layer(const std::string& id) {
    owner_only();
    erase_callback(layers_, id);
}

void DisplayHost::register_input_listener(const std::string& id,
                                          int priority,
                                          std::function<bool(const DisplayInputEvent&)> invoke_callback) {
    owner_only();
    running();
    if (id.empty() || !invoke_callback)
        throw std::invalid_argument("listener requires id and callback");
    erase_callback(inputs_, id);
    inputs_.push_back(
        std::make_shared<Input>(Input{current_resource_identity(), id, std::move(invoke_callback), priority}));
    std::stable_sort(inputs_.begin(), inputs_.end(), [](const auto& first, const auto& second) {
        return first->order_ > second->order_;
    });
}

void DisplayHost::unregister_input_listener(const std::string& id) {
    owner_only();
    erase_callback(inputs_, id);
}

void DisplayHost::register_overlay(const std::string& id, std::function<void(int, int, double)> invoke_callback) {
    owner_only();
    running();
    if (id.empty() || !invoke_callback)
        throw std::invalid_argument("overlay requires id and callback");
    erase_callback(overlays_, id);
    overlays_.push_back(std::make_shared<Draw>(Draw{current_resource_identity(), id, std::move(invoke_callback)}));
}

void DisplayHost::unregister_overlay(const std::string& id) {
    owner_only();
    erase_callback(overlays_, id);
}

void DisplayHost::register_sdl_event_filter(const std::string& id, std::function<bool(const void*)> invoke_callback) {
    owner_only();
    running();
    if (id.empty() || !invoke_callback)
        throw std::invalid_argument("filter requires id and callback");
    erase_callback(filters_, id);
    filters_.push_back(std::make_shared<Filter>(Filter{current_resource_identity(), id, std::move(invoke_callback)}));
}

void DisplayHost::unregister_sdl_event_filter(const std::string& id) {
    owner_only();
    erase_callback(filters_, id);
}

bool DisplayHost::simulate_pointer_down(float x, float y) {
    owner_only();
    {
        std::lock_guard lock(mutex_);
        if (stopped_)
            return false;
    }
    if (!std::isfinite(x) || !std::isfinite(y) || x < 0 || x > 1 || y < 0 || y > 1)
        return false;
    note_input();
    auto [width, height] = drawable_size();
    int logical_width = width, logical_height = height;
    SDL_Event event{};
    event.type = SDL_MOUSEBUTTONDOWN;
    event.button.button = SDL_BUTTON_LEFT;
    if (backend_.window()) {
        SDL_GetWindowSize(backend_.window(), &logical_width, &logical_height);
        event.button.windowID = SDL_GetWindowID(backend_.window());
    }
    event.button.state = SDL_PRESSED;
    event.button.clicks = 1;
    event.button.x = static_cast<int>(x * logical_width);
    event.button.y = static_cast<int>(y * logical_height);
    if (filter(event))
        return true;
    DisplayInputEvent translated;
    translated.kind = DisplayInputEvent::Kind::PointerDown;
    translated.norm_x = x;
    translated.norm_y = y;
    translated.x = x * width;
    translated.y = y * height;
    translated.button = 1;
    translated.width = width;
    translated.height = height;
    return input(translated);
}

void DisplayHost::remove_owner(const std::string& owner) {
    owner_only();
    auto remove = [&](auto& list) {
        for (auto& callback : list)
            if (callback->identity_.owner == owner)
                callback->active_ = false;
        std::erase_if(list, [&](const auto& callback) {
            return callback->identity_.owner == owner;
        });
    };
    remove(layers_);
    remove(inputs_);
    remove(overlays_);
    remove(filters_);
}

void DisplayHost::tick(double delta_seconds) {
    owner_only();
    {
        std::lock_guard lock(mutex_);
        if (stopped_)
            return;
    }
    std::string error;
    {
        std::lock_guard lock(mutex_);
        if (!idle_.update())
            error = idle_.error();
    }
    if (!error.empty())
        alert("DISPLAY_BACKLIGHT", error);
    report_state();
    auto [width, height] = drawable_size();
    if (!headless_) {
        poll_input();
        {
            std::lock_guard lock(mutex_);
            if (!idle_.policy().frame_due())
                return;
        }
        if (SDL_GL_MakeCurrent(backend_.window(), backend_.context()) != 0)
            throw std::runtime_error(SDL_GetError());
        SDL_GL_GetDrawableSize(backend_.window(), &width, &height);
        {
            std::lock_guard lock(mutex_);
            width_ = width;
            height_ = height;
        }
    }
    if (width <= 0 || height <= 0)
        return;
    delta_seconds = std::isfinite(delta_seconds) ? std::clamp(delta_seconds, 0.0, kMaxFrameDeltaSeconds) : 0.0;
    if (!headless_) {
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        glViewport(0, 0, width, height);
        glDisable(GL_DEPTH_TEST);
        glDisable(GL_STENCIL_TEST);
        glDisable(GL_SCISSOR_TEST);
        glDisable(GL_CULL_FACE);
        glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
        glEnable(GL_BLEND);
        glBlendEquation(GL_FUNC_ADD);
        glBlendFuncSeparate(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA, GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
        glClearColor(0, 0, 0, is_transparent() ? 0.f : 1.f);
        glClear(GL_COLOR_BUFFER_BIT);
    }
    auto draw = [&](const auto& invoke_callback) {
        try {
            invoke_callback(width, height, delta_seconds);
        } catch (const std::exception& event) {
            alert("DISPLAY_DRAW", event.what());
        } catch (...) {
            alert("DISPLAY_DRAW", "unknown callback exception");
        }
        return false;
    };
    dispatch(layers_, draw);
    dispatch(overlays_, draw);
    if (!headless_)
        SDL_GL_SwapWindow(backend_.window());
    {
        std::lock_guard lock(mutex_);
        idle_.did_draw();
    }
}
} // namespace agentluo::display
