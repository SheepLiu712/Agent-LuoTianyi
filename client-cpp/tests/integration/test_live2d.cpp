/**
 * 依赖 Live2D 与显示模块测试夹具，验证模型状态、命中区域和 Stub 降级路径。
 */
#include <agentluo/support/module_config.hpp>
#include <agentluo/contracts/live2d.hpp>
#include <agentluo/contracts/call.hpp>
#include <agentluo/contracts/render_overlay.hpp>
#include <agentluo/contracts/abi.hpp>
#include <agentluo/contracts/audio.hpp>
#include <agentluo/contracts/chat.hpp>
#include <agentluo/contracts/display.hpp>
#include <agentluo/contracts/system.hpp>
#include <agentluo/contracts/json.hpp>
#include <agentluo/kernel/kernel_events.hpp>
#include <cstddef>
#include <cstdint>
#include <future>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#include "mod_live2d/mask_support.hpp"
#include "mod_live2d/texture_budget.hpp"
#include "mod_live2d/json_assets.hpp"
#include <agentluo/kernel/module_manager.hpp>
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdlib>
#include <dlfcn.h>
#include <filesystem>
#include <fstream>
#include <gtest/gtest.h>
#include <limits>
#include <thread>
#include <tuple>
#include <unistd.h>

namespace {
using namespace agentluo;
TEST(Live2DAssetBudget, ConfigurationUsesBytesAndRejectsInvalidLimits) {
    EXPECT_EQ(live2d_detail::AssetLimits{}.total_bytes, 16u * 1024 * 1024);
    EXPECT_EQ(live2d_detail::AssetLimits(Json{{"cubism_asset_total_bytes", 1024}}).total_bytes, 1024u);
    for (const Json value : {Json(0), Json(-1), Json(1.5), Json(true), Json("16MiB"), Json(67108865),
                             Json(std::numeric_limits<std::uint64_t>::max())})
        EXPECT_THROW(live2d_detail::AssetLimits(Json{{"cubism_asset_total_bytes", value}}), std::invalid_argument);
}
TEST(Live2DAssetBudget, MocAndModelShareLimitAndAlignedBuffersReleaseOnUnwind) {
    live2d_detail::AssetBudget budget(live2d_detail::AssetLimits(Json{{"cubism_asset_total_bytes", 1024}}));
    {
        live2d_detail::AlignedBuffer moc, model;
        moc.allocate(budget, 512, 64, "moc3");
        EXPECT_EQ(reinterpret_cast<std::uintptr_t>(moc.data()) % 64, 0u);
        const auto used = budget.used_bytes();
        EXPECT_THROW(model.allocate(budget, 512, 16, "Core model"), live2d_detail::AssetBudgetError);
        EXPECT_EQ(model.data(), nullptr);
        EXPECT_EQ(budget.used_bytes(), used);
        EXPECT_THROW(moc.allocate(budget, 16, 16, "moc3"), std::invalid_argument);
        model.allocate(budget, 128, 16, "Core model");
    }
    EXPECT_EQ(budget.used_bytes(), 0u);
    try {
        live2d_detail::AlignedBuffer moc;
        moc.allocate(budget, 512, 64, "moc3");
        throw std::runtime_error("Core rejected model");
    } catch (const std::runtime_error&) {}
    EXPECT_EQ(budget.used_bytes(), 0u);
    EXPECT_THROW(budget.check(std::numeric_limits<std::uint64_t>::max(), "oversized moc3"),
                 live2d_detail::AssetBudgetError);
    auto exact = budget.reserve(1024, "exact boundary");
    EXPECT_THROW(budget.reserve(1, "one byte over"), live2d_detail::AssetBudgetError);
}
class Live2DJsonAssets : public ::testing::Test {
  protected:
    std::filesystem::path root;
    void SetUp() override {
        char pattern[] = "/tmp/agentluo-assets-XXXXXX";
        const auto* made = ::mkdtemp(pattern);
        ASSERT_NE(made, nullptr);
        root = made;
    }
    void TearDown() override { std::filesystem::remove_all(root); }
    std::filesystem::path file(const std::string& name, const std::string& bytes) {
        const auto path = root / name;
        std::ofstream(path, std::ios::binary) << bytes;
        return path;
    }
};
TEST_F(Live2DJsonAssets, RepeatedFilesAndAllMotionAliasesShareOneStableTree) {
    live2d_detail::AssetBudget budget;
    live2d_detail::JsonAssets assets;
    const auto path = file("tap.motion3.json", R"({"Meta":{"Duration":1},"Curves":[],"padding":")" +
                            std::string(32768, 'x') + R"("})");
    const auto& motion = assets.load(path, budget);
    const auto loaded = budget.used_bytes();
    EXPECT_EQ(&assets.load(root / "." / "tap.motion3.json", budget), &motion);
    EXPECT_EQ(budget.used_bytes(), loaded);
    for (const auto name : {"Tap:0", "tap.motion3", "Tap"}) {
        assets.alias(name, motion, budget);
        EXPECT_EQ(assets.find(name), &motion);
    }
    EXPECT_LT(budget.used_bytes() - loaded, 1024u); // aliases have metadata, no JSON copies
    const auto aliases = budget.used_bytes();
    assets.alias("Tap", motion, budget);
    EXPECT_EQ(budget.used_bytes(), aliases);
    const auto& other = assets.load(file("other.json", "{}"), budget);
    assets.alias("Tap", other, budget); // preserve last-writer alias collision semantics
    EXPECT_EQ(assets.find("Tap"), &other);
    EXPECT_EQ(assets.find("Tap:0"), &motion);
    EXPECT_EQ(assets.find("missing"), nullptr);
}
TEST_F(Live2DJsonAssets, CumulativeJsonAndAliasAdmissionFailBeforeDomOrKeyCopy) {
    live2d_detail::AssetBudget budget(live2d_detail::AssetLimits(Json{{"cubism_asset_total_bytes", 512 * 1024}}));
    live2d_detail::JsonAssets assets;
    const auto& first = assets.load(file("first.json", R"({"text":")" + std::string(40000, 'a') + R"("})"), budget);
    // Model buffers share this ledger. Leave less than the second file's
    // scratch cost, independent of the standard library's string growth policy.
    auto model_buffers = budget.reserve(budget.remaining_bytes() - 128 * 1024, "moc3 + Core model");
    const auto before = budget.used_bytes();
    EXPECT_THROW(assets.load(file("second.json", R"({"text":")" + std::string(40000, 'b') + R"("})"), budget),
                 live2d_detail::AssetBudgetError);
    EXPECT_EQ(budget.used_bytes(), before);
    // Exhaust only remaining metadata capacity, without parsing another file.
    auto resident = budget.reserve(budget.remaining_bytes() - 8, "other resident model assets");
    EXPECT_THROW(assets.alias("new-alias", first, budget), live2d_detail::AssetBudgetError);
    EXPECT_EQ(assets.find("new-alias"), nullptr);
    EXPECT_THROW(live2d_detail::read_asset_json(file("invalid.json", "not JSON"), budget), live2d_detail::AssetBudgetError);
}
TEST_F(Live2DJsonAssets, MalformedStructuralAndOversizedInputsLeaveNoReservations) {
    live2d_detail::AssetBudget budget;
    for (const auto& bytes : {std::string("{\"a\":[1,"), std::string(33, '[') + "0" + std::string(33, ']'),
                              Json(std::vector<int>(8192, 0)).dump()}) {
        EXPECT_THROW(live2d_detail::read_asset_json(file("bad.json", bytes), budget), std::runtime_error);
        EXPECT_EQ(budget.used_bytes(), 0u);
    }
    const auto huge = root / "huge.json";
    std::ofstream(huge).put('{');
    std::filesystem::resize_file(huge, 1024 * 1024);
    EXPECT_THROW(live2d_detail::read_asset_json(huge, budget), live2d_detail::AssetBudgetError);
    EXPECT_EQ(budget.used_bytes(), 0u);
    EXPECT_NO_THROW(live2d_detail::read_asset_json(file("valid.json", "{}"), budget));
}
TEST_F(Live2DJsonAssets, CompactJsonIsChargedForItsTreeBeforeDomConstruction) {
    live2d_detail::AssetBudget budget(live2d_detail::AssetLimits(Json{{"cubism_asset_total_bytes", 128 * 1024}}));
    const auto compact = file("compact.json", Json(std::vector<int>(1024, 0)).dump());
    EXPECT_LT(std::filesystem::file_size(compact), 4096u);
    EXPECT_THROW(live2d_detail::read_asset_json(compact, budget), live2d_detail::AssetBudgetError);
    EXPECT_EQ(budget.used_bytes(), 0u);
}
TEST(Live2DTextureBudget, IncludesMipmapsDecodeUploadAndMaskReplacement) {
    live2d_detail::TextureBudget budget;
    EXPECT_EQ(budget.rgba_bytes(1024, 1024), 4u * 1024 * 1024);
    EXPECT_EQ(budget.mipmap_bytes(4, 2), 44u);
    EXPECT_THROW(budget.rgba_bytes(2048, 2048), std::length_error);
    EXPECT_THROW(budget.rgba_bytes(8192, 1), std::length_error);
    EXPECT_THROW(budget.rgba_bytes(0, 1), std::length_error);
    const auto largest = budget.rgba_bytes(1024, 1024);
    const auto available = budget.total_bytes - 3 * largest - 2 * budget.mask_bytes - budget.kDecoderBytes;
    EXPECT_NO_THROW(budget.check_peak(available, largest));
    EXPECT_THROW(budget.check_peak(available + 1, largest), std::length_error);
    EXPECT_NO_THROW(budget.check_mask(1024, 1024));
    EXPECT_THROW(budget.check_mask(1025, 1024), std::length_error);
    EXPECT_THROW(budget.check_mask(-1, 1024), std::length_error);
    EXPECT_THROW(budget.check_mask(1366, 768), live2d_detail::MaskBudgetError);
    EXPECT_THROW(budget.check_mask(1920, 1080), live2d_detail::MaskBudgetError);
    live2d_detail::TextureFootprint footprint;
    EXPECT_NO_THROW(footprint.add(budget, 1024, 1024));
    EXPECT_NO_THROW(footprint.add(budget, 1024, 1024));
    EXPECT_THROW(footprint.add(budget, 1024, 1024), std::length_error);
    EXPECT_EQ(footprint.count, 2u);
}
TEST(Live2DTextureBudget, ProfileLimitsAreValidatedAndCanBeReduced) {
    live2d_detail::TextureBudget budget({{"texture_max_dimension", 512},
                                  {"texture_max_bytes", 1024 * 1024},
                                  {"texture_total_bytes", 8 * 1024 * 1024},
                                  {"mask_max_bytes", 1024 * 1024}});
    EXPECT_NO_THROW(budget.rgba_bytes(512, 512));
    EXPECT_THROW(budget.rgba_bytes(513, 1), std::length_error);
    EXPECT_THROW(live2d_detail::TextureBudget(Json{{"texture_max_bytes", -1}}), std::invalid_argument);
    EXPECT_THROW(live2d_detail::TextureBudget(Json{{"texture_total_bytes", 0}}), std::invalid_argument);
    EXPECT_THROW(live2d_detail::TextureBudget(Json{{"texture_max_dimension", 8193}}), std::invalid_argument);
    EXPECT_THROW(live2d_detail::TextureBudget(Json{{"mask_max_bytes", 16 * 1024 * 1024}}), std::invalid_argument);
    live2d_detail::TextureBudget larger_screen({{"mask_max_bytes", 8 * 1024 * 1024}});
    EXPECT_NO_THROW(larger_screen.check_mask(1920, 1080));
}
TEST(Live2DMaskSupport, DrawsEveryMaskInOrderForNormalAndInvertedTargets) {
    const int masks[]{5, 9, 2};
    for (const bool inverted : {false, true}) {
        SCOPED_TRACE(inverted);
        std::vector<int> draws;
        for (const int index : live2d_detail::mask_drawables(masks, 3))
            draws.push_back(index);
        EXPECT_EQ(draws, (std::vector<int>{5, 9, 2}));
        int single_draws{};
        for ([[maybe_unused]] const int index : live2d_detail::mask_drawables(masks, 1))
            ++single_draws;
        EXPECT_EQ(single_draws, 1);
    }
    EXPECT_TRUE(live2d_detail::mask_drawables(masks, 0).empty());
    EXPECT_TRUE(live2d_detail::mask_drawables(masks, -1).empty());
    EXPECT_TRUE(live2d_detail::mask_drawables(nullptr, 3).empty());
}
class TouchChat final : public IChatService {
  public:
    std::vector<std::string> touches;
    void connect() override {
    }
    void disconnect() override {
    }
    bool chat_ready() const override {
        return true;
    }
    void send_touch(std::string area) override {
        touches.push_back(std::move(area));
    }
    void send_typing(std::size_t) override {
    }
    std::future<Json> ready() {
        std::promise<Json> p;
        p.set_value(Json::object());
        return p.get_future();
    }
    std::future<Json> send_text(std::string, std::string, bool) override {
        return ready();
    }
    std::future<Json> send_image(std::vector<std::byte>, std::string) override {
        return ready();
    }
    std::future<Json> send_image(Json, std::string) override {
        return ready();
    }
    std::future<Json> send_voice(Json, std::string) override {
        return ready();
    }
    std::future<Json> send_voice_pcm(std::vector<std::byte>, int) override {
        return ready();
    }
    std::future<Json> prepare_call_switch(std::string) override {
        return ready();
    }
    void send_llm_response(const Json&) override {
    }
};
class Live2D : public ::testing::Test {
  protected:
    EventBus bus;
    ServiceRegistry services;
    ModuleManager manager{bus, services, AGENTLUO_TEST_MODULE_DIR, agentluo::validate_contracts_abi};
    std::shared_ptr<ILive2DService> live;
    std::shared_ptr<IRenderOverlayHost> host;
    std::filesystem::path temp;
    void SetUp() override {
        char pattern[] = "/tmp/agentluo-live2d-XXXXXX";
        auto* dir = ::mkdtemp(pattern);
        ASSERT_NE(dir, nullptr);
        temp = dir;
        ASSERT_TRUE(manager.load_module({"display_sdl2", {}, agentluo::encode_module_config(Json{{"headless_test", true}})})) << manager.last_error();
        ASSERT_TRUE(manager.load_module({"live2d"})) << manager.last_error();
        live = services.find<ILive2DService>();
        host = services.find<IRenderOverlayHost>();
        ASSERT_TRUE(live);
        ASSERT_TRUE(host);
    }
    void TearDown() override {
        manager.unload_all();
        host.reset();
        live.reset();
        manager.tick_all(0);
        if (!temp.empty())
            std::filesystem::remove_all(temp);
    }
    void tick(int n = 1) {
        for (int i = 0; i < n; ++i)
            manager.tick_all(1.0 / 60);
    }
};
TEST_F(Live2D, HeadlessDynamicLoadExpressionsAndTransparency) {
    EXPECT_TRUE(manager.has_tick_modules());
    const auto modules = manager.list_modules();
    ASSERT_EQ(modules.size(), 2u);
    const auto found = std::find_if(modules.begin(), modules.end(), [](const auto& m) {
        return m.manifest.id == "live2d";
    });
    ASSERT_NE(found, modules.end());
    EXPECT_TRUE(found->manifest.requires_mods.empty());
    EXPECT_TRUE(found->manifest.optional_mods.empty());
    EXPECT_FALSE(found->manifest.needs_main_thread_tick);
    const auto dependencies = found->manifest.service_dependencies;
    ASSERT_EQ(dependencies.size(), 3u);
    EXPECT_EQ(dependencies[0].service_id, IDisplayHost::kServiceId);
    EXPECT_TRUE(dependencies[0].required);
    EXPECT_EQ(dependencies[1].service_id, IChatService::kServiceId);
    EXPECT_FALSE(dependencies[1].required);
    EXPECT_EQ(dependencies[2].service_id, IAudioService::kServiceId);
    EXPECT_FALSE(dependencies[2].required);
    EXPECT_EQ(live->status().backend, "stub");
    EXPECT_EQ(host->native_sdl_window(), nullptr);
    EXPECT_EQ(host->native_gl_context(), nullptr);
    EXPECT_EQ(host->drawable_size(), std::make_pair(1024, 768));
    bus.publish(ExpressionEvent{"微笑脸"});
    EXPECT_EQ(live->status().expression_id, "normal");
    EXPECT_TRUE(live->status().auto_blink);
    bus.publish(ExpressionEvent{"呆呆脸"});
    EXPECT_EQ(live->status().expression_id, "dumb");
    EXPECT_FALSE(live->status().auto_blink);
    EXPECT_FLOAT_EQ(live->status().mouth_open, 1);
    bus.publish(ExpressionEvent{"害怕脸"});
    EXPECT_NEAR(live->status().mouth_open, .732f, .00001f);
    for (const auto& pair : std::vector<std::pair<std::string, std::string>>{{"生气脸", "angry"},
                                                                             {"难过脸", "sad"},
                                                                             {"温柔脸", "ease"},
                                                                             {"喜欢脸", "like"},
                                                                             {"卖萌", "moemoe"},
                                                                             {"唱歌", "sing"}}) {
        bus.publish(ExpressionEvent{pair.first});
        EXPECT_EQ(live->status().expression_id, pair.second);
        EXPECT_TRUE(live->status().auto_blink);
    }
    live->set_transparent_background(false);
    tick(60);
    EXPECT_FALSE(live->status().transparent);
    EXPECT_EQ(live->status().rendered_frames, 60u);
    live->set_transparent_background(true);
    EXPECT_TRUE(live->status().transparent);
}
TEST_F(Live2D, AgentAndCallReactionsFollowStateAndExplicitExpressionsStillWin) {
    for (const auto& [state, expression, motion] : std::vector<std::tuple<std::string, std::string, std::string>>{
             {"listening", "ease", "Listen"}, {"thinking", "dumb", "Think"}, {"speaking", "normal", "Speak"},
             {"error", "sad", "Error"}, {"idle", "normal", "Idle"}}) {
        bus.publish(AgentStateEvent{state});
        EXPECT_EQ(live->status().expression_id, expression);
        EXPECT_EQ(live->status().last_motion, motion);
    }
    CallState call;
    call.status = CallState::Ringing;
    bus.publish(CallStateEvent{call});
    EXPECT_EQ(live->status().expression_id, "like");
    EXPECT_EQ(live->status().last_motion, "Ringing");
    call.status = CallState::Active;
    bus.publish(CallStateEvent{call});
    EXPECT_EQ(live->status().expression_id, "ease");
    EXPECT_EQ(live->status().last_motion, "Call");
    bus.publish(ExpressionEvent{"生气脸"});
    bus.publish(AgentStateEvent{"unknown"});
    EXPECT_EQ(live->status().expression_id, "angry");
    call.status = CallState::Ended;
    bus.publish(CallStateEvent{call});
    EXPECT_EQ(live->status().expression_id, "normal");
    EXPECT_EQ(live->status().last_motion, "Idle");
}
TEST_F(Live2D, StageControlsHitGeometryScaleOffsetsClippingAndUiUnload) {
    tick();
    EXPECT_EQ(live->simulate_click(.5f, .3f), "头");
    StageBoundsEvent stage{512, 192, 512, 384, 1024, 768, 1.f, 0, 0, "desktop"};
    bus.publish(stage);
    tick();
    EXPECT_TRUE(live->simulate_click(.5f, .3f).empty());
    EXPECT_EQ(live->simulate_click(.75f, .39f), "头");
    stage.stage_offset_x = 128;
    stage.stage_offset_y = 96;
    stage.stage_scale = .5f;
    bus.publish(stage);
    tick();
    EXPECT_EQ(live->simulate_click(.875f, .57f), "头");
    EXPECT_TRUE(live->simulate_click(.875f, .48f).empty());
    EXPECT_TRUE(live->simulate_click(.75f, .39f).empty());
    stage.stage_scale = 3;
    bus.publish(stage);
    tick();
    EXPECT_TRUE(live->simulate_click(.875f, .2f).empty());
    bus.publish(ModuleLifecycleEvent{"ui_shell", "stopped"});
    tick();
    EXPECT_EQ(live->simulate_click(.5f, .3f), "头");
}
TEST_F(Live2D, AudioThreadLipSyncSmoothingAndExactReset) {
    live->set_mouth_open(0);
    std::thread audio([&] {
        bus.publish(LipSyncFrameEvent{.75f});
    });
    audio.join();
    EXPECT_NEAR(live->status().mouth_open, .225f, .00001f);
    for (int i = 0; i < 30; ++i)
        bus.publish(LipSyncFrameEvent{.75f});
    EXPECT_NEAR(live->status().mouth_open, .75f, .0001f);
    bus.publish(LipSyncFrameEvent{0});
    EXPECT_FLOAT_EQ(live->status().mouth_open, 0);
    live->set_mouth_open(2);
    EXPECT_FLOAT_EQ(live->status().mouth_open, 1);
    live->set_expression("微笑脸");
    EXPECT_FLOAT_EQ(live->status().mouth_open, 1); // -1 保留口型
    live->set_mouth_open(std::numeric_limits<float>::quiet_NaN());
    EXPECT_FLOAT_EQ(live->status().mouth_open, 0);
}
TEST_F(Live2D, ThreeHitAreasActionsEventsAndSoftChatHotPlug) {
    std::vector<TouchEvent> touches;
    auto sub = bus.subscribe<TouchEvent>([&](const auto& e) {
        touches.push_back(e);
    });
    EXPECT_EQ(live->simulate_click(.5f, .3f), "头");
    EXPECT_EQ(live->status().last_motion, "Tap头");
    auto chat = std::make_shared<TouchChat>();
    services.register_service<IChatService>(chat);
    EXPECT_EQ(live->simulate_click(.3f, .7f), "手");
    EXPECT_EQ(live->status().last_motion, "Tap袖");
    EXPECT_EQ(live->simulate_click(.5f, .7f), "身体");
    EXPECT_EQ(live->status().last_motion, "Tap8");
    EXPECT_EQ(live->simulate_click(.7f, .7f), "手");
    EXPECT_EQ(chat->touches, (std::vector<std::string>{"手", "身体", "手"}));
    EXPECT_TRUE(services.unregister_service<IChatService>());
    EXPECT_EQ(live->simulate_click(.5f, .3f), "头");
    ASSERT_EQ(touches.size(), 5u);
    EXPECT_EQ(touches[1].region, "手");
    EXPECT_EQ(touches[1].action, "Tap袖");
    EXPECT_FLOAT_EQ(touches[1].x, .3f);
    EXPECT_TRUE(live->simulate_click(.02f, .02f).empty());
    EXPECT_TRUE(live->simulate_click(-.1f, .3f).empty());
    EXPECT_TRUE(live->simulate_click(1.1f, .3f).empty());
    EXPECT_TRUE(live->simulate_click(std::numeric_limits<float>::quiet_NaN(), .3f).empty());
    EXPECT_EQ(touches.size(), 5u);
    live->trigger_motion("倾听点头");
    EXPECT_EQ(live->status().last_motion, "倾听点头");
}
TEST_F(Live2D, OrderedOverlaysInputConsumptionUnregisterAndOwnerCleanup) {
    std::vector<std::string> order;
    int filter_calls{}, events{};
    auto sub = bus.subscribe<TouchEvent>([&](const auto&) {
        ++events;
    });
    {
        ResourceScope ui({"test-ui", {}});
        host->register_overlay("first", [&](int w, int h, double dt) {
            EXPECT_EQ(w, 1024);
            EXPECT_EQ(h, 768);
            EXPECT_NEAR(dt, 1.0 / 60, .000001);
            EXPECT_EQ(current_resource_identity().owner, "test-ui");
            order.push_back("first");
        });
        host->register_sdl_event_filter("ui", [&](const void* event) {
            EXPECT_NE(event, nullptr);
            ++filter_calls;
            return true;
        });
    }
    host->register_overlay("second", [&](int, int, double) {
        order.push_back("second");
        host->unregister_overlay("second");
    });
    EXPECT_TRUE(live->simulate_click(.5f, .3f).empty());
    EXPECT_EQ(filter_calls, 1);
    EXPECT_EQ(events, 0);
    tick(2);
    EXPECT_EQ(order, (std::vector<std::string>{"first", "second", "first"}));
    host->unregister_sdl_event_filter("ui");
    EXPECT_EQ(live->simulate_click(.5f, .3f), "头");
    EXPECT_EQ(events, 1);
    bus.publish(ModuleLifecycleEvent{"test-ui", "stopped"});
    tick();
    EXPECT_EQ(order.size(), 3u);
    host->register_overlay("replace", [&](int, int, double) {
        ADD_FAILURE() << "old callback executed";
    });
    host->register_overlay("replace", [&](int, int, double) {
        order.push_back("replacement");
    });
    tick();
    EXPECT_EQ(order.back(), "replacement");
    host->unregister_overlay("replace");
    tick();
    EXPECT_EQ(order.size(), 4u);
    host->register_sdl_event_filter("pass", [](const void*) {
        return false;
    });
    EXPECT_EQ(live->simulate_click(.5f, .3f), "头");
    host->unregister_sdl_event_filter("pass");
}
TEST_F(Live2D, HotUnloadUnregistersServicesReleasesCallbacksAndReloadsDso) {
    auto lifetime = std::make_shared<int>(42);
    std::weak_ptr<int> weak = lifetime;
    host->register_overlay("lifetime", [lifetime](int, int, double) {
    });
    lifetime.reset();
    tick();
    const auto frames = live->status().rendered_frames;
    ASSERT_TRUE(manager.unload_module("live2d")) << manager.last_error();
    EXPECT_FALSE(services.find<ILive2DService>());
    EXPECT_TRUE(services.find<IRenderOverlayHost>());
    tick();
    EXPECT_EQ(live->status().rendered_frames, frames);
    EXPECT_FALSE(weak.expired());
    ASSERT_TRUE(manager.unload_module("display_sdl2")) << manager.last_error();
    EXPECT_FALSE(services.find<IRenderOverlayHost>());
    EXPECT_TRUE(weak.expired());
    EXPECT_EQ(host->native_sdl_window(), nullptr);
    EXPECT_EQ(host->native_gl_context(), nullptr);
    bus.publish(ExpressionEvent{"呆呆脸"});
    bus.publish(LipSyncFrameEvent{.75f});
    live->set_expression("angry");
    EXPECT_EQ(live->status().expression_id, "normal");
    EXPECT_TRUE(live->simulate_click(.5f, .3f).empty());
    EXPECT_EQ(live->status().rendered_frames, frames);
    EXPECT_THROW(host->register_overlay("stopped",
                                        [](int, int, double) {
                                        }),
                 std::runtime_error);
    live.reset();
    host.reset();
    manager.tick_all(0);
    const auto path = (std::filesystem::path(AGENTLUO_TEST_MODULE_DIR) / "libmod_live2d.so").string();
    void* mapped = ::dlopen(path.c_str(), RTLD_NOW | RTLD_NOLOAD);
    EXPECT_EQ(mapped, nullptr) << "released module still mapped";
    if (mapped)
        ::dlclose(mapped);
    ASSERT_TRUE(manager.load_module({"display_sdl2", {}, agentluo::encode_module_config(Json{{"headless_test", true}})})) << manager.last_error();
    ASSERT_TRUE(manager.load_module({"live2d"})) << manager.last_error();
    live = services.find<ILive2DService>();
    host = services.find<IRenderOverlayHost>();
    ASSERT_TRUE(live);
    ASSERT_TRUE(host);
    EXPECT_EQ(live->status().rendered_frames, 0u);
    bus.publish(ExpressionEvent{"呆呆脸"});
    EXPECT_FALSE(live->status().auto_blink);
    tick();
    EXPECT_EQ(live->status().rendered_frames, 1u);
}
TEST_F(Live2D, ExternalMappingPartialOverridesAndInvalidConfigRollback) {
    ASSERT_TRUE(manager.unload_module("live2d"));
    ASSERT_TRUE(manager.unload_module("display_sdl2"));
    live.reset();
    host.reset();
    const auto mapping = temp / "interface.json";
    {
        std::ofstream out(mapping);
        out << Json{{"expression_projection", {{"测试脸", "custom"}}},
                    {"mouth_value_projection", {{"custom", .4}}},
                    {"touch_meshes", {{"头", "CustomHead"}, {"手", Json::array({"Hand1", "Hand2"})}}},
                    {"agent_states", {{"thinking", {{"expression", "测试脸"}, {"motion", "Ponder"}}}}},
                    {"call_states", {{"active", {{"motion", "OnCall"}}}}},
                    {"touch_motions", {{"头", "CustomTap"}}}}
                   .dump();
    }
    ASSERT_TRUE(manager.load_module({"display_sdl2", {}, agentluo::encode_module_config(Json{{"headless_test", true}, {"width", 800}, {"height", 600}})}))
        << manager.last_error();
    ASSERT_TRUE(manager.load_module({"live2d", {}, agentluo::encode_module_config(Json{{"interface_config_path", mapping.string()}})}))
        << manager.last_error();
    live = services.find<ILive2DService>();
    host = services.find<IRenderOverlayHost>();
    ASSERT_TRUE(live);
    ASSERT_TRUE(host);
    EXPECT_EQ(host->drawable_size(), std::make_pair(800, 600));
    bus.publish(AgentStateEvent{"thinking"});
    EXPECT_EQ(live->status().last_motion, "Ponder");
    CallState call;
    call.status = CallState::Active;
    bus.publish(CallStateEvent{call});
    EXPECT_EQ(live->status().last_motion, "OnCall");
    EXPECT_EQ(live->status().expression_id, "custom");
    EXPECT_FLOAT_EQ(live->status().mouth_open, .4f);
    live->set_expression("呆呆脸");
    EXPECT_FALSE(live->status().auto_blink); // 合并后保留内置条目
    EXPECT_EQ(live->simulate_click(.5f, .3f), "头");
    EXPECT_EQ(live->status().last_motion, "CustomTap");
    ASSERT_TRUE(manager.unload_module("live2d"));
    ASSERT_TRUE(manager.unload_module("display_sdl2"));
    live.reset();
    host.reset();
    {
        std::ofstream out(mapping);
        out << R"({"touch_meshes":{"头":[42]}})";
    }
    ASSERT_TRUE(manager.load_module({"display_sdl2", {}, agentluo::encode_module_config(Json{{"headless_test", true}})}));
    EXPECT_FALSE(manager.load_module({"live2d", {}, agentluo::encode_module_config(Json{{"interface_config_path", mapping.string()}})}));
    EXPECT_TRUE(services.find<IRenderOverlayHost>());
    ASSERT_TRUE(manager.unload_module("display_sdl2"));
    EXPECT_FALSE(services.find<ILive2DService>());
    EXPECT_FALSE(services.find<IRenderOverlayHost>());
    EXPECT_FALSE(manager.load_module({"display_sdl2", {}, agentluo::encode_module_config(Json{{"headless_test", true}, {"width", 0}})}));
    EXPECT_TRUE(manager.list_modules().empty());
}
TEST_F(Live2D, ConcurrentAudioEventsDuringUnloadKeepRetainedServiceInert) {
    std::atomic<bool> go{false}, started{false}, done{false};
    std::thread audio([&] {
        while (!go.load())
            std::this_thread::yield();
        bus.publish(LipSyncFrameEvent{.75f});
        started = true;
        while (!done.load()) {
            bus.publish(LipSyncFrameEvent{.75f});
            bus.publish(ExpressionEvent{"微笑脸"});
        }
    });
    go = true;
    while (!started.load())
        std::this_thread::yield();
    tick(2);
    EXPECT_TRUE(manager.unload_module("live2d"));
    done = true;
    audio.join();
    auto state = live->status();
    bus.publish(ExpressionEvent{"呆呆脸"});
    bus.publish(LipSyncFrameEvent{0});
    EXPECT_EQ(live->status().expression_id, state.expression_id);
    EXPECT_FLOAT_EQ(live->status().mouth_open, state.mouth_open);
    EXPECT_FALSE(services.find<ILive2DService>());
    EXPECT_TRUE(services.find<IRenderOverlayHost>());
}
}
