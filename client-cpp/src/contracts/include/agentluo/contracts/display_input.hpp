#pragma once
#include <cstdint>

namespace agentluo {
struct DisplayInputEvent {
    enum class Kind {
        PointerDown,
        PointerMove,
        PointerUp,
        PointerCancel,
        KeyDown,
        KeyUp,
        WindowResize,
        Quit
    };
    Kind kind{Kind::PointerMove};
    float x{}, y{}, norm_x{}, norm_y{};
    int button{}, key_code{}, width{}, height{};
    std::int64_t finger_id{-1}; // 鼠标事件时为 -1
    std::int64_t touch_id{-1};  // 鼠标事件时为 -1
    float pressure{1.f};
};

// Normalized coordinates use the drawable's top-left origin. IDs are scoped to a contact.
struct TouchContactEvent {
    static constexpr const char* kEventId = "agentluo.touch_contact.v1";
    // CancelAll is a window-wide reset. Cancel always identifies one contact.
    enum class Kind { Down, Move, Up, Cancel, CancelAll };
    Kind kind{Kind::Down};
    std::int64_t touch_id{}, finger_id{};
    float norm_x{}, norm_y{}, pressure{};
    int drawable_width{}, drawable_height{};
    std::uint64_t timestamp_ns{}; // Monotonic clock.
};

class IDisplayInputRouter {
  public:
    static constexpr const char* kServiceId = "agentluo.display_input_router.v1";
    virtual ~IDisplayInputRouter() = default;
    // Dispatch synchronously on the display owner thread. True means consumed.
    virtual bool dispatch_input(const DisplayInputEvent& event) = 0;
};
}
