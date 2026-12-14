#include "input_translator.hpp"
#include <chrono>

namespace agentluo::display {
bool is_activity(const SDL_Event& event) {
    switch (event.type) {
    case SDL_MOUSEBUTTONDOWN:
    case SDL_MOUSEBUTTONUP:
        return event.button.which != SDL_TOUCH_MOUSEID;
    case SDL_MOUSEMOTION:
        return event.motion.which != SDL_TOUCH_MOUSEID;
    case SDL_MOUSEWHEEL:
        return event.wheel.which != SDL_TOUCH_MOUSEID;
    case SDL_FINGERDOWN:
    case SDL_FINGERMOTION:
    case SDL_FINGERUP:
    case SDL_KEYDOWN:
    case SDL_KEYUP:
    case SDL_TEXTINPUT:
    case SDL_TEXTEDITING:
        return true;
    case SDL_WINDOWEVENT:
        return event.window.event == SDL_WINDOWEVENT_SIZE_CHANGED || event.window.event == SDL_WINDOWEVENT_RESIZED;
    default:
        return false;
    }
}

std::optional<TouchContactEvent> contact_event(const SDL_Event& event, int width, int height, bool captured) {
    using Kind = TouchContactEvent::Kind;
    TouchContactEvent contact;
    switch (event.type) {
    case SDL_FINGERDOWN:
    case SDL_FINGERMOTION:
    case SDL_FINGERUP:
        contact.kind = Kind::Move;
        if (event.type == SDL_FINGERDOWN)
            contact.kind = Kind::Down;
        if (event.type == SDL_FINGERUP)
            contact.kind = Kind::Up;
        // A filter can start capturing in the middle of an existing gesture.
        if (captured)
            contact.kind = Kind::Cancel;
        contact.touch_id = event.tfinger.touchId;
        contact.finger_id = event.tfinger.fingerId;
        contact.norm_x = event.tfinger.x;
        contact.norm_y = event.tfinger.y;
        contact.pressure = event.tfinger.pressure;
        break;
    case SDL_WINDOWEVENT:
        if (event.window.event != SDL_WINDOWEVENT_FOCUS_LOST && event.window.event != SDL_WINDOWEVENT_LEAVE &&
            event.window.event != SDL_WINDOWEVENT_HIDDEN && event.window.event != SDL_WINDOWEVENT_CLOSE)
            return {};
        contact.kind = Kind::CancelAll;
        break;
    case SDL_QUIT:
    case SDL_APP_WILLENTERBACKGROUND:
        contact.kind = Kind::CancelAll;
        break;
    default:
        return {};
    }
    contact.drawable_width = width;
    contact.drawable_height = height;
    const auto now = std::chrono::steady_clock::now().time_since_epoch();
    contact.timestamp_ns = std::chrono::duration_cast<std::chrono::nanoseconds>(now).count();
    return contact;
}
std::optional<DisplayInputEvent> translate(const SDL_Event& event, SDL_Window* window, int width, int height) {
    DisplayInputEvent translated;
    translated.width = width;
    translated.height = height;
    int logical_width = width, logical_height = height;
    if (window)
        SDL_GetWindowSize(window, &logical_width, &logical_height);
    switch (event.type) {
    case SDL_MOUSEBUTTONDOWN:
    case SDL_MOUSEBUTTONUP:
        if (event.button.which == SDL_TOUCH_MOUSEID)
            return {};
        translated.kind = event.type == SDL_MOUSEBUTTONDOWN ? DisplayInputEvent::Kind::PointerDown
                                                            : DisplayInputEvent::Kind::PointerUp;
        translated.button = event.button.button;
        translated.x = static_cast<float>(event.button.x);
        translated.y = static_cast<float>(event.button.y);
        break;
    case SDL_MOUSEMOTION:
        if (event.motion.which == SDL_TOUCH_MOUSEID)
            return {};
        translated.kind = DisplayInputEvent::Kind::PointerMove;
        translated.x = static_cast<float>(event.motion.x);
        translated.y = static_cast<float>(event.motion.y);
        break;
    case SDL_KEYDOWN:
    case SDL_KEYUP:
        translated.kind = event.type == SDL_KEYDOWN ? DisplayInputEvent::Kind::KeyDown : DisplayInputEvent::Kind::KeyUp;
        translated.key_code = event.key.keysym.sym;
        return translated;
    case SDL_QUIT:
        translated.kind = DisplayInputEvent::Kind::Quit;
        return translated;
    case SDL_WINDOWEVENT:
        if (event.window.event == SDL_WINDOWEVENT_CLOSE) {
            translated.kind = DisplayInputEvent::Kind::Quit;
            return translated;
        }
        if (event.window.event != SDL_WINDOWEVENT_SIZE_CHANGED && event.window.event != SDL_WINDOWEVENT_RESIZED)
            return {};
        translated.kind = DisplayInputEvent::Kind::WindowResize;
        if (window)
            SDL_GL_GetDrawableSize(window, &translated.width, &translated.height);
        return translated;
    default:
        return {};
    }
    if (logical_width <= 0 || logical_height <= 0)
        return {};
    translated.norm_x = translated.x / logical_width;
    translated.norm_y = translated.y / logical_height;
    translated.x = translated.norm_x * width;
    translated.y = translated.norm_y * height;
    return translated;
}

} // namespace agentluo::display
