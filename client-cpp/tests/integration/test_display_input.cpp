/**
 * 依赖显示输入转换实现和 GoogleTest，验证多指身份、压力与事件类型映射。
 */
#include <agentluo/kernel/module_manager.hpp>
#include <agentluo/support/module_config.hpp>
#include <agentluo/contracts/display_input.hpp>
#include <agentluo/contracts/system.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <cstdint>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#include "mod_display_sdl2/module.cpp"
#include <gtest/gtest.h>
#include <limits>
#include <fstream>
#if AGENTLUO_TEST_TOUCH_ENABLED && !AGENTLUO_DYNAMIC_MODULES
extern "C" agentluo::IModule* agentluo_create_input_touch();
#endif

namespace {
using namespace agentluo;
using namespace agentluo::display;
using namespace std::chrono_literals;
namespace fs = std::filesystem;

class DisplayInput : public ::testing::Test {
  protected:
    EventBus bus;
    ServiceRegistry services;
    ModuleManager manager{bus, services, AGENTLUO_TEST_MODULE_DIR, validate_contracts_abi};
    DisplayIdlePolicy::Clock::time_point now{};
    fs::path temp;
    std::unique_ptr<ModuleContext> context;
    std::shared_ptr<DisplayHost> host;
    std::vector<DisplayInputEvent> inputs;
    std::vector<Json> states, results;
    EventBus::Subscription state_sub;
    void SetUp() override {
        const auto stamp = DisplayIdlePolicy::Clock::now().time_since_epoch().count();
        temp = fs::temp_directory_path() / ("agentluo-display-input-" + std::to_string(stamp) + "-" +
                                            std::to_string(reinterpret_cast<std::uintptr_t>(this)));
        ASSERT_TRUE(fs::create_directories(temp));
        state_sub = bus.subscribe<SensorEvent>([&](const auto& event) {
            if (event.kind == "display.state")
                states.push_back(event.payload);
            if (event.kind == "display.control.result")
                results.push_back(event.payload);
        });
    }
    void TearDown() override {
        manager.unload_all();
        host.reset();
        context.reset();
        state_sub.reset();
        if (!temp.empty())
            fs::remove_all(temp);
    }
    void start(Json config = Json::object()) {
        config["headless_test"] = true;
        config["width"] = 800;
        config["height"] = 600;
        config["backlight_root"] = (temp / "backlight").string();
        manager.register_factory("display_sdl2", [this] {
            return new DisplayModule([this] { return now; });
        });
        ASSERT_TRUE(manager.load_module({"display_sdl2", {}, encode_module_config(config)})) << manager.last_error();
        host = std::dynamic_pointer_cast<DisplayHost>(services.find<IDisplayHost>());
        ASSERT_TRUE(host);
        ASSERT_TRUE(services.find<IDisplayInputRouter>());
#if AGENTLUO_TEST_TOUCH_ENABLED
#if !AGENTLUO_DYNAMIC_MODULES
        manager.register_factory("input_touch", agentluo_create_input_touch);
#endif
        ASSERT_TRUE(manager.load_module({"input_touch"})) << manager.last_error();
#endif
        host->register_input_listener("record", 0, [&](const auto& event) {
            inputs.push_back(event);
            return false;
        });
    }
    static SDL_Event finger(Uint32 kind, SDL_FingerID id, SDL_TouchID device, float pressure) {
        SDL_Event event{};
        event.type = kind;
        event.tfinger.fingerId = id;
        event.tfinger.touchId = device;
        event.tfinger.x = .5f;
        event.tfinger.y = .25f;
        event.tfinger.pressure = pressure;
        return event;
    }
    void write(const fs::path& path, const std::string& value) {
        fs::create_directories(path.parent_path());
        std::ofstream out(path);
        ASSERT_TRUE(out);
        out << value;
    }
};

#if AGENTLUO_TEST_TOUCH_ENABLED
TEST_F(DisplayInput, InterleavedFingersAndDevicesRetainIdentityPressureAndPixelCoordinates) {
    start();
    const SDL_FingerID first = (SDL_FingerID{1} << 40) + 7, second = first + 1;
    const SDL_TouchID device = (SDL_TouchID{1} << 42) + 3;
    host->process_event(finger(SDL_FINGERDOWN, first, device, .3f));
    host->process_event(finger(SDL_FINGERDOWN, second, device, .8f));
    host->process_event(finger(SDL_FINGERMOTION, first, device, .6f));
    host->process_event(finger(SDL_FINGERUP, second, device, 0.f));
    host->process_event(finger(SDL_FINGERDOWN, first, device + 1, 1.f));
    ASSERT_EQ(inputs.size(), 5u);
    EXPECT_EQ(inputs[0].finger_id, first);
    EXPECT_EQ(inputs[1].finger_id, second);
    EXPECT_EQ(inputs[2].finger_id, first);
    EXPECT_EQ(inputs[3].finger_id, second);
    EXPECT_EQ(inputs[4].touch_id, device + 1);
    EXPECT_EQ(inputs[0].kind, DisplayInputEvent::Kind::PointerDown);
    EXPECT_EQ(inputs[2].kind, DisplayInputEvent::Kind::PointerMove);
    EXPECT_EQ(inputs[3].kind, DisplayInputEvent::Kind::PointerUp);
    EXPECT_FLOAT_EQ(inputs[0].pressure, .3f);
    EXPECT_FLOAT_EQ(inputs[1].pressure, .8f);
    EXPECT_FLOAT_EQ(inputs[2].pressure, .6f);
    EXPECT_FLOAT_EQ(inputs[3].pressure, 0.f);
    for (std::size_t i = 0; i < inputs.size(); ++i) {
        const auto& event = inputs[i];
        EXPECT_EQ(event.button, 1);
        EXPECT_EQ(event.width, 800);
        EXPECT_EQ(event.height, 600);
        EXPECT_FLOAT_EQ(event.x, 400.f);
        EXPECT_FLOAT_EQ(event.y, 150.f);
        EXPECT_FLOAT_EQ(event.norm_x, .5f);
        EXPECT_FLOAT_EQ(event.norm_y, .25f);
        if (i < 4)
            EXPECT_EQ(event.touch_id, device);
    }
}

TEST_F(DisplayInput, CancelAndCaptureCleanOnlyMatchingContactsAndLeaveCancelsAll) {
    start();
    host->process_event(finger(SDL_FINGERDOWN, 7, 1, .4f));
    host->process_event(finger(SDL_FINGERDOWN, 7, 2, .7f));
    bus.publish(TouchContactEvent{TouchContactEvent::Kind::Cancel, 1, 7});
    host->process_event(finger(SDL_FINGERUP, 7, 1, 0));
    host->process_event(finger(SDL_FINGERMOTION, 7, 2, .9f));
    ASSERT_EQ(inputs.size(), 4u);
    EXPECT_EQ(inputs[2].kind, DisplayInputEvent::Kind::PointerCancel);
    EXPECT_EQ(inputs[2].touch_id, 1);
    EXPECT_EQ(inputs[3].touch_id, 2);
    host->register_sdl_event_filter("capture", [](const void*) { return true; });
    host->process_event(finger(SDL_FINGERUP, 7, 2, 0));
    host->unregister_sdl_event_filter("capture");
    EXPECT_EQ(inputs.back().kind, DisplayInputEvent::Kind::PointerCancel);
    host->process_event(finger(SDL_FINGERDOWN, 7, 1, .3f));
    host->process_event(finger(SDL_FINGERDOWN, 9, 2, .4f));
    SDL_Event leave{};
    leave.type = SDL_WINDOWEVENT;
    leave.window.event = SDL_WINDOWEVENT_LEAVE;
    host->process_event(leave);
    host->process_event(finger(SDL_FINGERMOTION, 9, 2, .7f));
    ASSERT_EQ(inputs.size(), 9u);
    EXPECT_EQ(inputs[7].kind, DisplayInputEvent::Kind::PointerCancel);
    EXPECT_EQ(inputs[8].kind, DisplayInputEvent::Kind::PointerCancel);
    EXPECT_FLOAT_EQ(inputs[8].pressure, .4f);
}
TEST_F(DisplayInput, RouterUsesPriorityAndMarshalsExternalContactsToOwner) {
    start();
    int consumed{};
    host->register_input_listener("ui", 10, [&](const auto& input) {
        ++consumed;
        EXPECT_EQ(input.finger_id, 42);
        return true;
    });
    std::thread other([&] {
        bus.publish(TouchContactEvent{TouchContactEvent::Kind::Down, 8, 42, .5f, .25f, .7f, 800, 600});
    });
    other.join();
    EXPECT_EQ(consumed, 0);
    manager.tick_all(0);
    EXPECT_EQ(consumed, 1);
    EXPECT_TRUE(inputs.empty());
    host->unregister_input_listener("ui");
}
#endif
TEST_F(DisplayInput, WithoutTouchModuleOnlyNeutralContactsArePublished) {
    start();
#if AGENTLUO_TEST_TOUCH_ENABLED
    ASSERT_TRUE(manager.unload_module("input_touch"));
#endif
    std::vector<TouchContactEvent> events;
    auto sub = bus.subscribe<TouchContactEvent>([&](const auto& event) { events.push_back(event); });
    host->process_event(finger(SDL_FINGERDOWN, 3, 4, .5f));
    ASSERT_EQ(events.size(), 1u);
    EXPECT_EQ(events.front().kind, TouchContactEvent::Kind::Down);
    EXPECT_GT(events.front().timestamp_ns, 0u);
    EXPECT_EQ(events.front().drawable_width, 800);
    EXPECT_TRUE(inputs.empty());
    SDL_Event key{};
    key.type = SDL_KEYDOWN;
    key.key.keysym.sym = SDLK_RETURN;
    host->process_event(key);
    ASSERT_EQ(inputs.size(), 1u);
    EXPECT_EQ(inputs.front().key_code, SDLK_RETURN);
}

TEST_F(DisplayInput, MouseAndSimulationKeepSentinelsAndTouchMouseDuplicatesStaySuppressed) {
    start();
    SDL_Event event{};
    event.type = SDL_MOUSEBUTTONDOWN;
    event.button.button = SDL_BUTTON_LEFT;
    event.button.x = 400;
    event.button.y = 150;
    host->process_event(event);
    event.type = SDL_MOUSEBUTTONUP;
    host->process_event(event);
    event = {};
    event.type = SDL_MOUSEMOTION;
    event.motion.x = 400;
    event.motion.y = 150;
    host->process_event(event);
    EXPECT_FALSE(host->simulate_pointer_down(.5f, .25f));
    ASSERT_EQ(inputs.size(), 4u);
    EXPECT_EQ(inputs[0].kind, DisplayInputEvent::Kind::PointerDown);
    EXPECT_EQ(inputs[0].button, 1);
    EXPECT_EQ(inputs[1].kind, DisplayInputEvent::Kind::PointerUp);
    EXPECT_EQ(inputs[2].kind, DisplayInputEvent::Kind::PointerMove);
    for (const auto& input : inputs) {
        EXPECT_EQ(input.finger_id, -1);
        EXPECT_EQ(input.touch_id, -1);
        EXPECT_FLOAT_EQ(input.pressure, 1.f);
        EXPECT_FLOAT_EQ(input.x, 400.f);
        EXPECT_FLOAT_EQ(input.y, 150.f);
        EXPECT_FLOAT_EQ(input.norm_x, .5f);
        EXPECT_FLOAT_EQ(input.norm_y, .25f);
    }
    event.motion.which = SDL_TOUCH_MOUSEID;
    host->process_event(event);
    event = {};
    event.type = SDL_MOUSEBUTTONDOWN;
    event.button.which = SDL_TOUCH_MOUSEID;
    host->process_event(event);
    EXPECT_EQ(inputs.size(), 4u);
    EXPECT_FALSE(host->simulate_pointer_down(-1, .5f));
    EXPECT_FALSE(host->simulate_pointer_down(std::numeric_limits<float>::quiet_NaN(), .5f));
    EXPECT_EQ(inputs.size(), 4u);
}

TEST(DisplayIdlePolicyTest, DefaultThresholdAndFrameDeadlineUseMonotonicTime) {
    DisplayIdlePolicy::Clock::time_point now{};
    DisplayIdlePolicy policy(Json::object(), [&] {
        return now;
    });
    EXPECT_TRUE(policy.active());
    EXPECT_EQ(policy.frame_ms(), 16);
    EXPECT_TRUE(policy.frame_due());
    policy.did_draw();
    now += 59999ms;
    policy.update();
    EXPECT_TRUE(policy.active());
    now += 1ms;
    policy.update();
    EXPECT_FALSE(policy.active());
    EXPECT_EQ(policy.frame_ms(), 100);
    policy.did_draw();
    EXPECT_FALSE(policy.frame_due());
    now += 99ms;
    EXPECT_FALSE(policy.frame_due());
    now += 1ms;
    EXPECT_TRUE(policy.frame_due());
    policy.note_input();
    EXPECT_TRUE(policy.active());
    EXPECT_EQ(policy.frame_ms(), 16);
    EXPECT_TRUE(policy.frame_due());
    EXPECT_EQ(policy.status().at("last_input_ms").get<std::int64_t>(), 60100);
}

TEST(DisplayIdlePolicyTest, ConfigurationRejectsInvalidValuesAndSupportsCustomIntervals) {
    DisplayIdlePolicy::Clock::time_point now{};
    DisplayIdlePolicy policy({{"dim_after_seconds", 2.5}, {"idle_frame_ms", 250}}, [&] {
        return now;
    });
    now += 2500ms;
    policy.update();
    EXPECT_FALSE(policy.active());
    EXPECT_EQ(policy.frame_ms(), 250);
    EXPECT_THROW(DisplayIdlePolicy({{"dim_after_seconds", -1}}), std::invalid_argument);
    EXPECT_THROW(DisplayIdlePolicy({{"idle_frame_ms", 15}}), std::invalid_argument);
    EXPECT_THROW(DisplayIdlePolicy({{"idle_frame_ms", 1001}}), std::invalid_argument);
    EXPECT_THROW(DisplayIdlePolicy({{"dim_after_seconds", std::numeric_limits<double>::infinity()}}),
                 std::invalid_argument);
}

TEST_F(DisplayInput, CapturedEventsWakeBeforeFilterAndHeadlessStillDrawsEveryTick) {
    start({{"dim_after_seconds", 1.0}, {"idle_frame_ms", 250}});
    int frames{}, filters{};
    host->register_render_layer("frame", 0, [&](int, int, double) {
        ++frames;
    });
    host->register_sdl_event_filter("capture", [&](const void*) {
        ++filters;
        return true;
    });
    host->tick(.016);
    ASSERT_FALSE(states.empty());
    EXPECT_TRUE(states.back().at("active").get<bool>());
    std::vector<SDL_Event> events;
    events.push_back(finger(SDL_FINGERDOWN, 1, 2, .5f));
    events.push_back(finger(SDL_FINGERMOTION, 1, 2, .7f));
    events.push_back(finger(SDL_FINGERUP, 1, 2, 0.f));
    for (auto type :
         {SDL_MOUSEBUTTONDOWN, SDL_MOUSEBUTTONUP, SDL_MOUSEMOTION, SDL_MOUSEWHEEL, SDL_KEYDOWN, SDL_KEYUP}) {
        SDL_Event event{};
        event.type = type;
        events.push_back(event);
    }
    for (auto type : {SDL_WINDOWEVENT_SIZE_CHANGED, SDL_WINDOWEVENT_RESIZED}) {
        SDL_Event event{};
        event.type = SDL_WINDOWEVENT;
        event.window.event = type;
        events.push_back(event);
    }
    for (const auto& event : events) {
        now += 2s;
        host->tick(.016);
        EXPECT_FALSE(states.back().at("active").get<bool>());
        EXPECT_EQ(states.back().at("frame_ms").get<int>(), 250);
        host->process_event(event);
        EXPECT_TRUE(states.back().at("active").get<bool>());
        host->tick(.016);
        EXPECT_TRUE(states.back().at("active").get<bool>());
    }
    EXPECT_EQ(filters, static_cast<int>(events.size()));
    EXPECT_TRUE(inputs.empty());
    EXPECT_EQ(frames, 1 + 2 * static_cast<int>(events.size()));
    EXPECT_EQ(states.back().at("frame_ms").get<int>(), 16);
    EXPECT_EQ(host->native_handle("sdl_window"), nullptr);
    EXPECT_EQ(host->native_handle("gl_context"), nullptr);
    EXPECT_EQ(SDL_WasInit(SDL_INIT_VIDEO), 0u);
    host->release();
    const auto count = states.size();
    now += 5s;
    host->tick(.016);
    host->process_event(events.front());
    EXPECT_FALSE(host->set_brightness(0));
    EXPECT_EQ(states.size(), count);
}

TEST_F(DisplayInput, UnavailableBacklightAndInvalidCommandsExplicitlyFail) {
    start();
    host->tick(.016);
    EXPECT_FALSE(states.back().at("brightness_available").get<bool>());
    EXPECT_TRUE(states.back().at("brightness").is_null());
    EXPECT_FALSE(host->set_brightness(0));
    host->control({{"action", "set_brightness"}, {"value", 0}});
    ASSERT_EQ(results.size(), 1u);
    EXPECT_FALSE(results.back().at("ok").get<bool>());
    EXPECT_FALSE(results.back().at("error").get<std::string>().empty());
    for (const auto& value :
         std::vector<Json>{-1, 1.5, "10", Json(nullptr), std::numeric_limits<std::uint64_t>::max()}) {
        host->control({{"action", "set_brightness"}, {"value", value}});
        EXPECT_FALSE(results.back().at("ok").get<bool>());
    }
    const auto count = results.size();
    host->control({{"action", 1}});
    host->control(Json::array());
    EXPECT_EQ(results.size(), count);
}

TEST_F(DisplayInput, DisplayControlEventsRunOnOwnerThreadAndPublishExplicitResults) {
    Json config = {{"headless_test", true}, {"backlight_root", (temp / "missing").string()}};
    context = std::make_unique<ModuleContext>(bus, services, encode_module_config(config), manager.owner_dispatcher(),
                                              RuntimePaths{});
    DisplayModule module;
    module.init(*context);
    module.start();
    std::thread remote([&] {
        bus.publish(SensorEvent{"display.control", {{"action", "status"}}});
    });
    remote.join();
    EXPECT_TRUE(states.empty());
    manager.tick_all(0);
    ASSERT_FALSE(states.empty());
    EXPECT_TRUE(states.back().at("headless_test").get<bool>());
    bus.publish(SensorEvent{"display.control", {{"action", "set_brightness"}, {"value", 0}}});
    ASSERT_EQ(results.size(), 1u);
    EXPECT_FALSE(results.back().at("ok").get<bool>());
    EXPECT_FALSE(results.back().at("error").get<std::string>().empty());
    module.stop();
}

TEST_F(DisplayInput, BacklightProbeNeverWritesAndValidatesRangeReadbackAndDisappearance) {
    const auto device = temp / "backlight" / "panel";
    write(device / "brightness", "120\n");
    write(device / "max_brightness", "255\n");
    start();
    host->control({{"action", "status"}});
    EXPECT_TRUE(states.back().at("brightness_available").get<bool>());
    EXPECT_EQ(states.back().at("brightness").get<int>(), 120);
    EXPECT_EQ(states.back().at("max_brightness").get<int>(), 255);
    EXPECT_FALSE(host->set_brightness(256));
    EXPECT_FALSE(host->set_brightness(-1));
    EXPECT_EQ(states.back().at("brightness").get<int>(), 120);
    host->control({{"action", "set_brightness"}, {"value", 80}});
    ASSERT_FALSE(results.empty());
    EXPECT_TRUE(results.back().at("ok").get<bool>());
    EXPECT_EQ(states.back().at("brightness").get<int>(), 80);
    EXPECT_TRUE(host->set_brightness(0));
    EXPECT_EQ(states.back().at("brightness").get<int>(), 0);
    fs::remove(device / "brightness");
    EXPECT_FALSE(host->set_brightness(1));
    EXPECT_FALSE(fs::exists(device / "brightness"));
    EXPECT_FALSE(states.back().at("brightness_available").get<bool>());
    EXPECT_FALSE(states.back().at("brightness_error").get<std::string>().empty());
}

TEST_F(DisplayInput, TimedStandbyRestoresCurrentPanelLevelOnInputCommandAndRelease) {
    const auto device = temp / "backlight" / "panel";
    write(device / "brightness", "120\n");
    write(device / "max_brightness", "255\n");
    start({{"dim_after_seconds", 1}, {"screen_off_after_seconds", 3}, {"standby_brightness", 4}});
    auto brightness = [&] {
        int value = -1;
        std::ifstream(device / "brightness") >> value;
        return value;
    };
    now += 1s;
    host->tick(.016);
    EXPECT_FALSE(states.back().at("screen_off").get<bool>());
    EXPECT_EQ(states.back().at("frame_ms"), 100);
    write(device / "brightness", "85\n");
    now += 2s;
    host->tick(.016);
    EXPECT_TRUE(states.back().at("screen_off").get<bool>());
    EXPECT_EQ(states.back().at("saved_brightness"), 85);
    EXPECT_GT(states.back().at("frame_ms").get<int>(), 100);
    EXPECT_EQ(brightness(), 4);
    SDL_Event synthetic{};
    synthetic.type = SDL_MOUSEMOTION;
    synthetic.motion.which = SDL_TOUCH_MOUSEID;
    host->process_event(synthetic);
    EXPECT_EQ(brightness(), 4);
    host->process_event(finger(SDL_FINGERDOWN, 1, 2, .5f));
    EXPECT_EQ(brightness(), 85);
    EXPECT_TRUE(states.back().at("saved_brightness").is_null());
    EXPECT_TRUE(states.back().at("active").get<bool>());
    now += 3s;
    host->tick(.016);
    EXPECT_EQ(brightness(), 4);
    bus.publish(SensorEvent{"display.control", {{"action", "wake"}}});
    EXPECT_EQ(brightness(), 85);
    ASSERT_FALSE(results.empty());
    EXPECT_EQ(results.back().at("ok"), true);
    EXPECT_EQ(states.back().at("screen_off"), false);
    now += 3s;
    host->tick(.016);
    host->release();
    EXPECT_EQ(brightness(), 85);
}
TEST_F(DisplayInput, MalformedBacklightAttributesAreNotAdvertised) {
    write(temp / "backlight" / "broken" / "brightness", "10\n");
    write(temp / "backlight" / "broken" / "max_brightness", "0\n");
    start();
    host->tick(.016);
    EXPECT_FALSE(states.back().at("brightness_available").get<bool>());
    EXPECT_FALSE(host->set_brightness(0));
}
TEST_F(DisplayInput, FailedRestoreRetainsSavedBrightnessUntilNextInput) {
    const auto device = temp / "backlight" / "panel";
    write(device / "brightness", "78\n");
    write(device / "max_brightness", "255\n");
    start({{"screen_off_after_seconds", 2}});
    now += 2s;
    host->tick(.016);
    ASSERT_EQ(states.back().at("brightness"), 0);
    fs::remove(device / "brightness");
    bus.publish(SensorEvent{"display.control", {{"action", "wake"}}});
    ASSERT_FALSE(results.empty());
    EXPECT_EQ(results.back().at("ok"), false);
    EXPECT_EQ(states.back().at("saved_brightness"), 78);
    write(device / "brightness", "0\n");
    SDL_Event key{};
    key.type = SDL_KEYDOWN;
    host->process_event(key);
    EXPECT_EQ(states.back().at("brightness"), 78);
    EXPECT_TRUE(states.back().at("saved_brightness").is_null());
}
}
