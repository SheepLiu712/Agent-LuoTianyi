/**
 * 依赖 UI shell、Schema renderer 与 CPU ImGui 测试环境，验证布局、交互和绘制契约。
 */
#if defined(IMGUI_VERSION) || defined(SDL_MAJOR_VERSION)
#error "Public UI shell contract must not include graphics headers"
#endif
#include <agentluo/contracts/ui_shell.hpp>
#include <agentluo/contracts/ui_layout.hpp>
#include <agentluo/contracts/ui_plugin.hpp>
#include <agentluo/contracts/auth.hpp>
#include <agentluo/contracts/display.hpp>
#include "mod_pairing/qr.hpp"
#include <agentluo/contracts/call.hpp>
#include <agentluo/contracts/chat.hpp>
#include <agentluo/contracts/dynamics.hpp>
#include <agentluo/contracts/system.hpp>
#include <agentluo/contracts/json.hpp>
#include <cstddef>
#include <functional>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#include "mod_ui_shell/builtin_plugins/builtin_plugins.hpp"
#include <atomic>
#include <chrono>
#include <filesystem>
#include <fstream>
#include <future>
#include <gtest/gtest.h>
#include <imgui_internal.h>
#include <thread>
#include <ui_shell/layout_store.hpp>
#include <ui_shell/memory_budget.hpp>
#include <ui_shell/schema_renderer.hpp>
#include <ui_shell/shell_core.hpp>

using namespace agentluo;
using namespace agentluo::ui_shell;
using namespace std::chrono_literals;
namespace {
struct Workspace {
    std::filesystem::path root;
    RuntimePaths paths;
    Workspace() {
        static std::atomic<unsigned> serial{};
        root = std::filesystem::temp_directory_path() /
               ("agentluo-ui-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()) + "-" +
                std::to_string(++serial));
        if (!std::filesystem::create_directory(root))
            throw std::runtime_error("test directory already exists");
        paths.config_dir = (root / "config").string();
        paths.data_dir = (root / "data").string();
        std::filesystem::create_directories(root / "config/ui_plugins");
        for (const auto* name : {"ui_layout.json", "ui_themes.json"})
            std::filesystem::copy_file(std::filesystem::path(AGENTLUO_UI_TEST_CONFIG_DIR) / name,
                                       root / "config" / name);
    }
    ~Workspace() {
        std::error_code ec;
        std::filesystem::remove_all(root, ec);
    }
};
struct ScopedCurrentPath {
    std::filesystem::path previous = std::filesystem::current_path();
    explicit ScopedCurrentPath(const std::filesystem::path& path) {
        std::filesystem::current_path(path);
    }
    ~ScopedCurrentPath() {
        std::error_code error;
        std::filesystem::current_path(previous, error);
    }
};
struct CpuImGui {
    ImGuiContext* context = ImGui::CreateContext();
    CpuImGui() {
        ImGui::SetCurrentContext(context);
        auto& io = ImGui::GetIO();
        io.IniFilename = nullptr;
        io.LogFilename = nullptr;
        io.DisplaySize = ImVec2(1024, 768);
        io.DeltaTime = 1.f / 60;
        io.Fonts->AddFontDefault();
        unsigned char* pixels{};
        int width{}, height{};
        io.Fonts->GetTexDataAsRGBA32(&pixels, &width, &height);
        io.Fonts->SetTexID(1);
    }
    ~CpuImGui() {
        ImGui::DestroyContext(context);
    }
    template <class Fn> void frame(Fn&& draw) {
        ImGui::NewFrame();
        draw();
        ImGui::Render();
    }
};
struct Backend {
    static constexpr const char* kServiceId = "test.ui.backend";
};
struct CapturedPlugins : IUiShellService {
    std::map<std::string, UiPluginDescriptor> entries;
    void register_plugin(UiPluginDescriptor value) override {
        entries[value.plugin_id] = std::move(value);
    }
    void unregister_plugin(const std::string& id) override {
        entries.erase(id);
    }
    bool load_declarative_plugin_file(const std::string&) override {
        return false;
    }
    bool load_declarative_plugin_json(const Json&) override {
        return false;
    }
    void set_plugin_visible(const std::string&, bool) override {
    }
    bool is_plugin_visible(const std::string&) const override {
        return true;
    }
    void set_plugin_order(const std::string&, int) override {
    }
    void set_plugin_slot(const std::string&, UiSlot) override {
    }
    void apply_layout_config(const Json&) override {
    }
    Json export_layout_config() const override {
        return Json::object();
    }
    void save_layout_config() override {
    }
    void apply_layout_preset(const std::string&) override {
    }
    void set_theme(const std::string&) override {
    }
    std::string current_theme() const override {
        return "light_tianyi";
    }
    void open_drawer(const std::string&) override {
    }
    void close_drawer() override {
    }
    std::string active_drawer() const override {
        return {};
    }
    Json list_plugins() const override {
        return Json::array();
    }
};
std::shared_ptr<builtin::UiAppBridge> test_bridge(Json& state) {
    auto bridge = std::make_shared<builtin::UiAppBridge>();
    bridge->snapshot = [&state] {
        return state;
    };
    bridge->has_service = [](const auto&) {
        return true;
    };
    bridge->submit = [](const auto&, const auto&) {
    };
    bridge->theme = [] {
        return std::string("light_tianyi");
    };
    bridge->layout = [] {
        return Json::object();
    };
    bridge->plugins = [] {
        return Json::array();
    };
    return bridge;
}
template <class T> struct Presence {
    static constexpr auto kServiceId = T::kServiceId;
};
class UiShellTest : public ::testing::Test {
  protected:
    ResourceScope identity_scope{{"ui_shell_test", {}}};
    Workspace workspace;
    ServiceRegistry services;
    EventBus events;
    std::unique_ptr<UiShellCore> shell;
    void SetUp() override {
        shell = std::make_unique<UiShellCore>(services, events, workspace.paths);
    }
    UiPluginDescriptor plugin(std::string id = "test.plugin") {
        UiPluginDescriptor desc;
        desc.plugin_id = std::move(id);
        desc.title = "Test";
        return desc;
    }
    Json status(const std::string& id = "test.plugin") {
        for (const auto& item : shell->list_plugins())
            if (item.at("plugin_id") == id)
                return item;
        throw std::runtime_error("plugin missing");
    }
};

TEST(UiShellContract, LayoutRoundTripAndTransactionalValidation) {
    UiLayoutConfig value;
    value.dock_position = "top";
    value.stage_offset_y = -42;
    const Json original = value;
    auto restored = original.get<UiLayoutConfig>();
    EXPECT_EQ(Json(restored), original);
    from_json(Json{{"drawer_side", "left"}}, restored);
    EXPECT_EQ(restored.dock_position, "top");
    const Json before = restored;
    EXPECT_THROW(from_json(Json{{"dock_position", "invalid"}, {"stage_scale", 2}}, restored), std::invalid_argument);
    EXPECT_EQ(Json(restored), before);
    EXPECT_THROW(from_json(Json{{"drawer_width_ratio", 2}}, restored), std::invalid_argument);
    for (const auto slot : {UiSlot::HudLeft,
                            UiSlot::HudRight,
                            UiSlot::DockDrawer,
                            UiSlot::DockOverlay,
                            UiSlot::Overlay,
                            UiSlot::Modal,
                            UiSlot::StageWidget})
        EXPECT_EQ(Json(slot).get<UiSlot>(), slot);
    EXPECT_THROW(ui_slot_from_name("typo"), std::invalid_argument);
    // 语音优先布局字段可往返转换，并拒绝未知值。
    from_json(Json{{"layout_mode", "voice"}, {"navigation", "none"}}, restored);
    EXPECT_EQ(restored.layout_mode, "voice");
    EXPECT_EQ(restored.navigation, "none");
    const Json voice_before = restored;
    EXPECT_THROW(from_json(Json{{"layout_mode", "grid"}}, restored), std::invalid_argument);
    EXPECT_THROW(from_json(Json{{"navigation", "tabs"}}, restored), std::invalid_argument);
    EXPECT_EQ(Json(restored), voice_before);
}
TEST_F(UiShellTest, BackendAvailabilityAndUiPreferenceStayIndependent) {
    auto desc = plugin();
    desc.required_services = {Backend::kServiceId};
    shell->register_plugin(desc);
    EXPECT_TRUE(status()["ui_visible"]);
    EXPECT_FALSE(status()["backend_ready"]);
    shell->set_plugin_visible(desc.plugin_id, false);
    services.register_service<Backend>(std::make_shared<Backend>());
    EXPECT_TRUE(status()["backend_ready"]);
    EXPECT_FALSE(status()["effectively_visible"]);
    shell->set_plugin_visible(desc.plugin_id, true);
    EXPECT_TRUE(status()["effectively_visible"]);
    services.unregister_service<Backend>();
    EXPECT_TRUE(shell->is_plugin_visible(desc.plugin_id));
    EXPECT_FALSE(status()["effectively_visible"]);
    EXPECT_THROW(shell->open_drawer(desc.plugin_id), std::invalid_argument);
}
TEST_F(UiShellTest, PluginLifecycleAndProtectedVisibility) {
    auto desc = plugin();
    desc.allow_hide = false;
    shell->register_plugin(desc);
    EXPECT_THROW(shell->register_plugin(desc), std::invalid_argument);
    EXPECT_THROW(shell->set_plugin_visible(desc.plugin_id, false), std::invalid_argument);
    shell->apply_layout_config({{"plugins", {{desc.plugin_id, {{"visible", false}}}}}});
    EXPECT_TRUE(status()["ui_visible"]);
    shell->open_drawer(desc.plugin_id);
    EXPECT_EQ(shell->active_drawer(), desc.plugin_id);
    shell->set_plugin_slot(desc.plugin_id, UiSlot::HudRight);
    EXPECT_TRUE(shell->active_drawer().empty());
    shell->unregister_plugin(desc.plugin_id);
    shell->unregister_plugin(desc.plugin_id);
    EXPECT_TRUE(shell->list_plugins().empty());
}
TEST_F(UiShellTest, SaveReloadPreservesUnknownPluginOverridesAndFailuresStayDirty) {
    const Json patch{{"plugins", {{"future.plugin", {{"slot", "hud_left"}, {"visible", false}, {"order", 7}}}}},
                     {"layout", {{"dock_position", "right"}, {"drawer_side", "left"}}}};
    shell->apply_layout_config(patch);
    EXPECT_TRUE(shell->layout_dirty());
    shell->save_layout_config();
    EXPECT_FALSE(shell->layout_dirty());
    Json persisted;
    std::ifstream saved_file(workspace.root / "data/ui_layout.json");
    saved_file >> persisted;
    EXPECT_FALSE(persisted.contains("presets"));
    UiShellCore restored(services, events, workspace.paths);
    EXPECT_EQ(restored.export_layout_config()["plugins"]["future.plugin"], patch["plugins"]["future.plugin"]);
    auto desc = plugin("future.plugin");
    restored.register_plugin(desc);
    EXPECT_FALSE(restored.is_plugin_visible(desc.plugin_id));
    EXPECT_EQ(restored.list_plugins()[0]["slot"], "hud_left");
    const auto before = restored.export_layout_config();
    EXPECT_THROW(restored.apply_layout_config({{"layout", {{"drawer_width_ratio", 9}}}}), std::invalid_argument);
    EXPECT_EQ(restored.export_layout_config(), before);
    EXPECT_THROW(restored.apply_layout_config({{"plugins", nullptr}}), std::invalid_argument);
    // 在应为目录的位置放置文件，触发真实的持久化失败。
    RuntimePaths bad_paths = workspace.paths;
    bad_paths.data_dir = (workspace.root / "blocker").string();
    std::ofstream(bad_paths.data_dir) << "file";
    LayoutStore failed(bad_paths);
    failed.apply({{"theme", "dark_moonlight"}});
    EXPECT_THROW(failed.save(), std::exception);
    EXPECT_TRUE(failed.dirty());
}
TEST_F(UiShellTest, PresetsAndSensorThemeDoNotControlBackends) {
    auto chat = plugin("builtin.chat"), manager = plugin("builtin.kernel_mgr");
    manager.allow_hide = false;
    shell->register_plugin(chat);
    shell->register_plugin(manager);
    shell->apply_layout_preset("zen");
    EXPECT_FALSE(shell->is_plugin_visible(chat.plugin_id));
    EXPECT_TRUE(shell->is_plugin_visible(manager.plugin_id));
    shell->apply_layout_preset("rail_left");
    EXPECT_TRUE(shell->is_plugin_visible(chat.plugin_id));
    EXPECT_EQ(shell->export_layout_config()["layout"]["dock_position"], "left");
    events.publish(SensorEvent{"light", {{"lux", 10}}});
    EXPECT_EQ(shell->current_theme(), "dark_moonlight");
    shell->set_plugin_visible(chat.plugin_id, false);
    events.publish(SensorEvent{"light", {{"lux", 300}}});
    EXPECT_EQ(shell->current_theme(), "light_tianyi");
    shell->set_theme("dark_moonlight");
    EXPECT_EQ(shell->current_theme(), "dark_moonlight");
    EXPECT_THROW(shell->set_theme("missing"), std::invalid_argument);
    shell->apply_layout_config(
        {{"auto_theme_from_light_sensor", false}, {"light_sensor_dark_threshold_lux", 12}});
    EXPECT_FALSE(shell->export_layout_config()["auto_theme_from_light_sensor"].get<bool>());
    EXPECT_EQ(shell->export_layout_config()["light_sensor_dark_threshold_lux"], 12);
    events.publish(SensorEvent{"light", {{"lux", 300}}});
    EXPECT_EQ(shell->current_theme(), "dark_moonlight");
}
TEST_F(UiShellTest, DefaultsRemainReadOnlyAndUnownedNativeCallbacksAreRejected) {
    RuntimePaths paths = workspace.paths;
    paths.data_dir.clear();
    LayoutStore store(paths);
    store.apply({{"theme", "dark_moonlight"}});
    EXPECT_THROW(store.save(), std::runtime_error);
    EXPECT_TRUE(store.dirty());
    ResourceScope neutral({});
    EXPECT_THROW(shell->register_plugin(plugin("unowned")), std::invalid_argument);
}
TEST_F(UiShellTest, DeclarativeReloadAndFileRemoval) {
    const auto path = workspace.root / "config/ui_plugins/example.json";
    Json manifest{{"plugin_id", "thirdparty.test"},
                  {"title", "Example"},
                  {"schema", {{"blocks", Json::array({{{"type", "text"}, {"text", "hello"}}})}}}};
    std::ofstream(path) << manifest.dump();
    EXPECT_EQ(shell->scan_declarative_plugins(), 1U);
    EXPECT_EQ(status("thirdparty.test")["title"], "Example");
    manifest["title"] = "Updated";
    std::ofstream(path) << manifest.dump();
    shell->scan_declarative_plugins();
    EXPECT_EQ(status("thirdparty.test")["title"], "Updated");
    std::ofstream(path) << "{broken";
    shell->scan_declarative_plugins();
    EXPECT_EQ(status("thirdparty.test")["title"], "Updated");
    std::filesystem::remove(path);
    shell->scan_declarative_plugins();
    EXPECT_TRUE(shell->list_plugins().empty());
    manifest["schema"] = {{"blocks", Json::array({{{"type", "unknown"}}})}};
    EXPECT_FALSE(shell->load_declarative_plugin_json(manifest));
}
TEST_F(UiShellTest, GraphicsOwnerAndShutdownAreEnforced) {
    auto result = std::async(std::launch::async, [&] {
        try {
            shell->render_frame(1024, 768, 0.016);
        } catch (const std::logic_error&) {
            return true;
        }
        return false;
    });
    EXPECT_TRUE(result.get());
    shell->register_plugin(plugin());
    shell->shutdown();
    shell->shutdown();
    EXPECT_TRUE(shell->list_plugins().empty());
    EXPECT_THROW(shell->register_plugin(plugin()), std::runtime_error);
    EXPECT_FALSE(shell->load_declarative_plugin_json(Json::object()));
}
TEST_F(UiShellTest, VoiceProfileAppliesBeforeSavedOverridesAndPublishesDrawableBounds) {
    LayoutStore initial(workspace.paths, "voice");
    EXPECT_FALSE(initial.dirty());
    EXPECT_EQ(initial.layout().layout_mode, "voice");
    EXPECT_EQ(initial.layout().navigation, "none");
    initial.apply_preset("rail_left");
    initial.save();
    LayoutStore saved(workspace.paths, "voice");
    EXPECT_EQ(saved.layout().layout_mode, "rail");
    EXPECT_EQ(saved.layout().navigation, "dock");
    StageBoundsEvent published;
    auto watch = events.subscribe<StageBoundsEvent>([&](const auto& event) { published = event; });
    shell->apply_layout_preset("voice");
    shell->apply_layout_config({{"layout", {{"stage_scale", 1.1}, {"stage_offset_x", -7}, {"voice_content_max_ratio", .3}}}});
    shell->render_frame(1024, 768, .016);
    EXPECT_EQ(published.layout_mode, "voice");
    EXPECT_EQ(published.drawable_width, 1024);
    EXPECT_EQ(published.drawable_height, 768);
    EXPECT_FLOAT_EQ(published.stage_offset_x, -7);
    EXPECT_FLOAT_EQ(published.stage_scale, 1.1f);
    EXPECT_GT(published.width, 650);
    EXPECT_FLOAT_EQ(published.width, shell->stage_bounds().width);
    EXPECT_FLOAT_EQ(published.y, shell->compute_stage_bounds(1024, 768).y);
    EXPECT_THROW(shell->apply_layout_config({{"layout", {{"voice_content_max_ratio", .8}}}}), std::invalid_argument);
}
TEST_F(UiShellTest, BackdropUsesValidatedThemeTokensAndPrototypeColors) {
    const auto file = workspace.root / "config/ui_themes.json";
    const auto themes = read_ui_json(file).at("themes");
    EXPECT_EQ(themes.at("light_tianyi").at("colors").at("subtle"), "#f1f8fc");
    EXPECT_EQ(themes.at("dark_moonlight").at("colors").at("accent"), "#b4a2f5");
    ThemeCatalog defaults;
    for (const auto* id : {"light_tianyi", "dark_moonlight"}) {
        EXPECT_EQ(defaults.get(id).tokens, themes.at(id));
        for (const auto* key : {"inner", "mid", "outer", "star"})
            EXPECT_TRUE(themes.at(id).at("stage_backdrop").contains(key));
    }
    std::ofstream(file) << R"({"themes":{"dark_moonlight":{"stage_backdrop":{"star":"#ff0000","mid":"bad"}}}})";
    ThemeCatalog custom(file);
    EXPECT_FLOAT_EQ(custom.get("dark_moonlight").backdrop("star").x, 1.f);
    EXPECT_FLOAT_EQ(custom.get("dark_moonlight").backdrop("mid").x, defaults.get("dark_moonlight").backdrop("mid").x);
}
TEST_F(UiShellTest, VoiceCardDrawsPairingModulesWithoutModalOrDock) {
    CpuImGui gui;
    services.register_service<Presence<IAuthService>>(std::make_shared<Presence<IAuthService>>());
    const std::string url = "http://192.168.1.42:8721";
    const auto matrix = pairing_detail::QrEncoder{}.encode(url);
    Json state{{"logged_in", false}, {"pairing", {{"url", url}, {"code", "012345"},
               {"qr_size", matrix.size}, {"qr_matrix", matrix.rows}}}};
    auto bridge = test_bridge(state);
    bridge->layout = [&] { return shell->export_layout_config(); };
    builtin::register_all(*shell, bridge);
    shell->apply_layout_preset("voice");
    shell->set_plugin_visible("builtin.auth", true);
    const auto auth = status("builtin.auth");
    EXPECT_EQ(auth.at("ui_visible"), true);
    EXPECT_EQ(auth.at("backend_ready"), true);
    EXPECT_EQ(auth.at("effectively_visible"), false);
    EXPECT_TRUE(shell->is_plugin_visible("builtin.auth"));
    auto draw = [&] {
        gui.frame([&] { shell->render_frame(1024, 768, .016); });
        int dark_vertices = 0;
        for (const auto* list : ImGui::GetDrawData()->CmdLists)
            for (const auto& vertex : list->VtxBuffer)
                if (vertex.col == IM_COL32_BLACK)
                    ++dark_vertices;
        return dark_vertices;
    };
    draw();
    draw();
    int dark_modules = 0;
    for (const auto& row : matrix.rows)
        dark_modules += std::count(row.begin(), row.end(), '1');
    EXPECT_EQ(draw(), 4 * dark_modules);
    EXPECT_FALSE(ImGui::FindWindowByName("##ui_shell_dock"));
    EXPECT_TRUE(gui.context->OpenPopupStack.empty());
    state["pairing"]["qr_matrix"][0] = "invalid";
    EXPECT_EQ(draw(), 0);
    state["pairing"]["qr_matrix"] = matrix.rows;
    state["logged_in"] = true;
    EXPECT_EQ(draw(), 0);
    shell->apply_layout_preset("rail_left");
    EXPECT_EQ(status("builtin.auth").at("effectively_visible"), true);
    state["logged_in"] = false;
    draw();
    draw();
    draw();
    ASSERT_FALSE(gui.context->OpenPopupStack.empty());
    const auto* modal = gui.context->OpenPopupStack.back().Window;
    ASSERT_NE(modal, nullptr);
    EXPECT_FALSE(modal->ScrollbarY);
    shell->apply_layout_preset("voice");
    draw();
    EXPECT_TRUE(gui.context->OpenPopupStack.empty());
    EXPECT_EQ(status("builtin.auth").at("effectively_visible"), false);
    shell->apply_layout_config({{"layout", {{"navigation", "dock"}}}});
    EXPECT_EQ(status("builtin.auth").at("effectively_visible"), true);
}
TEST_F(UiShellTest, VoiceLayoutKeepsStageShareAndHidesNavigation) {
    CpuImGui gui;
    auto nav = plugin("test.nav");
    nav.slot = UiSlot::DockDrawer;
    auto widget = plugin("test.widget");
    widget.slot = UiSlot::StageWidget;
    widget.hud_text_provider = [] {
        return std::string("status text");
    };
    shell->register_plugin(nav);
    shell->register_plugin(widget);
    shell->apply_layout_config({{"layout", {{"layout_mode", "voice"}, {"navigation", "none"}}}});
    for (int frame = 0; frame < 4; ++frame)
        gui.frame([&] {
            shell->render_frame(1024, 768, 0.25);
        });
    const auto landscape = shell->stage_bounds();
    const auto* status_line = ImGui::FindWindowByName("##ui_status_line");
    const auto* content = ImGui::FindWindowByName("##ui_content");
    ASSERT_TRUE(status_line);
    ASSERT_TRUE(content);
    EXPECT_GT(status_line->Size.x, 990.f);
    EXPECT_FLOAT_EQ(status_line->Pos.x, 14.f);
    EXPECT_GT(content->Pos.x, landscape.x + landscape.width);
    EXPECT_GT(content->Size.x, 390.f);
    EXPECT_GT(content->Size.y, 690.f);
    // 内容停靠短边：横屏时舞台获得长边空间。
    EXPECT_GT(landscape.width, 1024.f * 0.55f);
    EXPECT_GT(landscape.height, 768.f * 0.55f);
    const auto landscape_static = shell->compute_stage_bounds(1024, 768);
    EXPECT_FLOAT_EQ(landscape_static.width, landscape.width);
    EXPECT_FLOAT_EQ(landscape_static.height, landscape.height);
    for (int frame = 0; frame < 4; ++frame)
        gui.frame([&] {
            shell->render_frame(800, 1280, 0.25);
        });
    const auto portrait = shell->stage_bounds();
    content = ImGui::FindWindowByName("##ui_content");
    ASSERT_TRUE(content);
    EXPECT_GT(content->Pos.y, portrait.y + portrait.height);
    EXPECT_GT(content->Size.x, 770.f);
    EXPECT_GT(content->Size.y, 470.f);
    EXPECT_GT(portrait.height, 1280.f * 0.55f);
    EXPECT_GT(portrait.width, 800.f * 0.55f);
    const auto portrait_static = shell->compute_stage_bounds(800, 1280);
    EXPECT_FLOAT_EQ(portrait_static.height, portrait.height);
    EXPECT_FLOAT_EQ(portrait_static.width, portrait.width);
    // 侧栏模式保留旧布局骨架：导航侧栏加完整宽度，
    // 因此舞台更宽，但侧栏会重新显示在屏幕上。
    shell->apply_layout_config({{"layout", {{"layout_mode", "rail"}, {"navigation", "dock"}}}});
    for (int frame = 0; frame < 4; ++frame)
        gui.frame([&] {
            shell->render_frame(1024, 768, 0.25);
        });
    EXPECT_GT(shell->stage_bounds().width, landscape.width);
    shell->apply_layout_config({{"layout", {{"layout_mode", "rail"}, {"navigation", "none"}}}});
    for (int frame = 0; frame < 4; ++frame)
        gui.frame([&] {
            shell->render_frame(1024, 768, 0.25);
        });
    EXPECT_FLOAT_EQ(shell->stage_bounds().width, shell->compute_stage_bounds(1024, 768).width);
}
TEST_F(UiShellTest, RegistrationAndConfigSnapshotsCanRunConcurrently) {
    std::atomic<bool> failed{};
    std::vector<std::thread> threads;
    for (int t = 0; t < 4; ++t)
        threads.emplace_back([&, t] {
            ResourceScope identity{{"ui_shell_test", {}}};
            try {
                for (int n = 0; n < 50; ++n) {
                    const auto id = "parallel." + std::to_string(t) + "." + std::to_string(n);
                    shell->register_plugin(plugin(id));
                    shell->set_plugin_visible(id, false);
                    shell->set_plugin_order(id, n);
                    (void)shell->export_layout_config();
                    (void)shell->list_plugins();
                    shell->unregister_plugin(id);
                }
            } catch (...) {
                failed = true;
            }
        });
    for (auto& thread : threads)
        thread.join();
    EXPECT_FALSE(failed);
    EXPECT_TRUE(shell->list_plugins().empty());
}
TEST_F(UiShellTest, UnregisterQuiescesAnInFlightProvider) {
    CpuImGui gui;
    std::promise<void> entered, removing, removed;
    auto entered_future = entered.get_future();
    auto removing_future = removing.get_future();
    auto removed_future = removed.get_future();
    auto desc = plugin();
    desc.schema_provider = [&] {
        entered.set_value();
        if (removing_future.wait_for(2s) != std::future_status::ready)
            throw std::runtime_error("remover did not start");
        EXPECT_EQ(removed_future.wait_for(5ms), std::future_status::timeout);
        return Json{{"blocks", Json::array()}};
    };
    shell->register_plugin(desc);
    shell->open_drawer(desc.plugin_id);
    std::thread remover([&] {
        if (entered_future.wait_for(2s) != std::future_status::ready)
            return;
        removing.set_value();
        shell->unregister_plugin(desc.plugin_id);
        removed.set_value();
    });
    for (int frame = 0; frame < 4 && removed_future.wait_for(0ms) != std::future_status::ready; ++frame)
        gui.frame([&] {
            shell->render_frame(1024, 768, 1.0 / 60);
        });
    remover.join();
    EXPECT_EQ(removed_future.wait_for(0ms), std::future_status::ready);
    EXPECT_TRUE(shell->active_drawer().empty());
}
TEST(UiSchema, AllPrototypeBlocksAndMalformedSchemas) {
    CpuImGui gui;
    ThemeCatalog catalog;
    UiSchemaRenderer renderer;
    const Json schema{
        {"blocks",
         Json::array(
             {{{"type", "card"},
               {"title", "Nested card"},
               {"blocks", Json::array({{{"type", "text"}, {"text", "Nested text"}}})}},
              {{"type", "tags"}, {"items", Json::array({{{"text", "tag"}, {"tone", "accent"}}})}},
              {{"type", "section"}, {"text", "Section"}},
              {{"type", "row_header"}, {"label", "Header"}, {"button", "Refresh"}, {"action", "refresh"}},
              {{"type", "composer"}, {"label", "Compose"}, {"value", "draft"}, {"action", "send"}},
              {{"type", "feed_card"}, {"author", "Author"}, {"text", "Body"}},
              {{"type", "metrics_grid"}, {"items", Json::array({{{"label", "Metric"}, {"value", 42}}})}},
              {{"type", "switch_grid"},
               {"items",
                Json::array({{{"id", "grid_switch"}, {"label", "Grid switch"}, {"on", true}, {"action", "switch"}}})}},
              {{"type", "switch_list"}, {"items", Json::array({{{"label", "List switch"}, {"on", false}}})}},
              {{"type", "progress_card"},
               {"title", "Progress"},
               {"percent", 120},
               {"actions", Json::array({{{"label", "Reset"}, {"action", "reset"}}})}},
              {{"type", "kv_form"},
               {"fields", Json::array({{{"id", "token"}, {"label", "Token"}, {"secret", true}, {"value", "secret"}}})},
               {"action", "save"}},
              {{"type", "text"}, {"text", "End"}}})}};
    ASSERT_TRUE(UiSchemaRenderer::validate(schema));
    for (int n = 0; n < 3; ++n)
        gui.frame([&] {
            catalog.get("light_tianyi").apply();
            ImGui::SetNextWindowSize(ImVec2(900, 700));
            ImGui::Begin("schema");
            renderer.render("test", schema, catalog.get("light_tianyi"), {});
            ImGui::End();
        });
    EXPECT_FALSE(UiSchemaRenderer::validate({{"blocks", Json::array({{{"type", "switch"}, {"on", "bad"}}})}}));
    EXPECT_FALSE(UiSchemaRenderer::validate({{"blocks", Json::array({{{"type", "grid"}, {"columns", 0}}})}}));
    EXPECT_FALSE(UiSchemaRenderer::validate({{"type", "button"}, {"payload", 5}}));
    EXPECT_TRUE(UiSchemaRenderer::validate({{"type", "slider"}, {"min", 0}, {"max", 1}}));
    EXPECT_FALSE(UiSchemaRenderer::validate({{"type", "slider"}, {"min", 1}, {"max", 0}}));
    EXPECT_FALSE(UiSchemaRenderer::validate({{"type", "slider"}, {"min", 0}, {"max", 1}, {"value", "bad"}}));
}
TEST(UiSchema, ButtonDispatchesDeclaredPayloadExactlyOnce) {
    CpuImGui gui;
    ThemeCatalog catalog;
    UiSchemaRenderer renderer;
    const Json schema{{"type", "button"}, {"label", "Run"}, {"action", "test.run"}, {"payload", {{"minutes", 25}}}};
    int calls = 0;
    Json received;
    const UiActionHandler action = [&](const std::string& id, const Json& payload) {
        EXPECT_EQ(id, "test.run");
        ++calls;
        received = payload;
    };
    ImVec2 center;
    const auto frame = [&] {
        gui.frame([&] {
            catalog.get("light_tianyi").apply();
            ImGui::SetNextWindowPos(ImVec2(0, 0));
            ImGui::SetNextWindowSize(ImVec2(500, 500));
            ImGui::Begin("interaction");
            renderer.render("test", schema, catalog.get("light_tianyi"), action);
            const auto min = ImGui::GetItemRectMin(), max = ImGui::GetItemRectMax();
            center = ImVec2((min.x + max.x) / 2, (min.y + max.y) / 2);
            ImGui::End();
        });
    };
    frame();
    frame();
    ImGui::GetIO().AddMousePosEvent(center.x, center.y);
    ImGui::GetIO().AddMouseButtonEvent(0, true);
    frame();
    ImGui::GetIO().AddMouseButtonEvent(0, false);
    frame();
    EXPECT_EQ(calls, 1);
    EXPECT_EQ(received, Json({{"minutes", 25}}));
}
TEST(UiSchema, SliderDispatchesWhileDraggingAndPreservesDeclaredPayload) {
    CpuImGui gui;
    ThemeCatalog catalog;
    UiSchemaRenderer renderer;
    Json schema{{"type", "slider"},
                {"min", 0.0},
                {"max", 1.0},
                {"value", 0.2},
                {"action", "settings.layout_field"},
                {"payload", {{"key", "stage_scale"}}}};
    int calls = 0;
    Json received;
    ImVec2 minimum_px, maximum_px;
    const auto frame = [&] {
        gui.frame([&] {
            catalog.get("light_tianyi").apply();
            ImGui::SetNextWindowPos(ImVec2(0, 0));
            ImGui::SetNextWindowSize(ImVec2(500, 500));
            ImGui::Begin("slider_interaction");
            renderer.render("slider_test",
                            schema,
                            catalog.get("light_tianyi"),
                            [&](const std::string& action, const Json& payload) {
                                EXPECT_EQ(action, "settings.layout_field");
                                EXPECT_EQ(payload.at("key"), "stage_scale");
                                ++calls;
                                received = payload;
                                schema["value"] = payload.at("value");
                            });
            minimum_px = ImGui::GetItemRectMin();
            maximum_px = ImGui::GetItemRectMax();
            ImGui::End();
        });
    };
    frame();
    frame();
    const float center_y_px = (minimum_px.y + maximum_px.y) * 0.5f;
    const float width_px = maximum_px.x - minimum_px.x;
    ImGui::GetIO().AddMousePosEvent(minimum_px.x + width_px * 0.2f, center_y_px);
    ImGui::GetIO().AddMouseButtonEvent(0, true);
    frame();
    ImGui::GetIO().AddMousePosEvent(minimum_px.x + width_px * 0.8f, center_y_px);
    frame();
    ASSERT_GT(calls, 0);
    EXPECT_GT(received.at("value").get<double>(), 0.6);
    const int calls_before_release = calls;
    ImGui::GetIO().AddMouseButtonEvent(0, false);
    frame();
    EXPECT_EQ(calls, calls_before_release);
    EXPECT_EQ(schema.at("value"), received.at("value"));
}
TEST(UiBuiltinRegression, LoggedOutCredentialsAndAgreementActionsAreReachable) {
    CpuImGui gui;
    ThemeCatalog themes(AGENTLUO_UI_TEST_CONFIG_DIR "/ui_themes.json");
    Json state{{"user_id", "登录"}, {"server_url", "http://test"}};
    auto bridge = test_bridge(state);
    std::string submitted;
    Json payload;
    bridge->submit = [&](const auto& action, const auto& args) {
        submitted = action;
        payload = args;
    };
    CapturedPlugins plugins;
    builtin::register_auth(plugins, bridge);
    auto& auth = plugins.entries.at("builtin.auth");
    ImGuiWindow* window{};
    auto draw = [&] {
        gui.frame([&] {
            themes.get("light_tianyi").apply();
            ImGui::SetNextWindowSize(ImVec2(700, 1000));
            ImGui::Begin("auth_regression");
            window = ImGui::GetCurrentWindow();
            auth.custom_draw(themes.get("light_tianyi").tokens, 650, 950);
            ImGui::End();
        });
    };
    draw();
    ImGui::ActivateItemByID(window->GetID("登录"));
    draw();
    EXPECT_EQ(submitted, "auth.login");
    EXPECT_EQ(payload.at("server_url"), "http://test");
    submitted.clear();
    state["agreement_required"] = true;
    state["agreement"] = {{"version", "v2"}, {"content", "Agreement"}};
    draw();
    ImGui::ActivateItemByID(window->GetID("同意并重试"));
    draw();
    EXPECT_EQ(submitted, "auth.accept");
}
TEST(UiBuiltinRegression, CarouselAdvancesAtConfiguredTimeAndWraps) {
    CpuImGui gui;
    ThemeCatalog themes(AGENTLUO_UI_TEST_CONFIG_DIR "/ui_themes.json");
    auto tokens = themes.get("light_tianyi").tokens;
    tokens["metrics"]["carousel_seconds"] = 2;
    Json state{{"sensors", {{"temperature", {{"celsius", 23}}}}}, {"unread_count", 3}};
    CapturedPlugins plugins;
    builtin::register_stage(plugins, test_bridge(state));
    auto& carousel = plugins.entries.at("builtin.stage.carousel");
    auto draw = [&](float seconds) {
        ImGui::GetIO().DeltaTime = seconds;
        gui.frame([&] {
            ImGui::SetNextWindowSize(ImVec2(600, 400));
            ImGui::Begin("carousel_regression");
            carousel.custom_draw(tokens, 500, 300);
            ImGui::End();
        });
        // 文字直接进入绘制列表；用顶点及颜色验证活动分页圆点。
        auto* window = ImGui::FindWindowByName("carousel_regression");
        std::vector<float> dots;
        const auto color = ImGui::ColorConvertFloat4ToU32(UiTheme{"light_tianyi", tokens}.color("accent_deep"));
        for (const auto& vertex : window->DrawList->VtxBuffer)
            if (vertex.col == color)
                dots.push_back(vertex.pos.x);
        return dots;
    };
    const auto first = draw(0.1f);
    EXPECT_EQ(draw(1.f), first);
    const auto second = draw(1.f);
    EXPECT_FALSE(second == first);
    EXPECT_EQ(draw(2.f), first);
    state["sensors"] = Json::object();
    state["unread_count"] = 0;
    draw(10.f);
    state["sensors"] = {{"temperature", {{"celsius", 23}}}};
    EXPECT_FALSE(draw(0.1f).empty());
}
TEST_F(UiShellTest, VoiceStatusLineHasNoAccountAction) {
    CpuImGui gui;
    services.register_service<Presence<IAuthService>>(std::make_shared<Presence<IAuthService>>());
    Json state{{"user_id", "登录"}, {"logged_in", false}};
    auto bridge = test_bridge(state);
    std::string submitted;
    Json payload;
    bridge->submit = [&](const auto& action, const auto& args) {
        submitted = action;
        payload = args;
    };
    builtin::register_hud(*shell, bridge);
    for (const auto& item : shell->list_plugins())
        if (item.at("plugin_id") != "builtin.hud.auth")
            shell->unregister_plugin(item.at("plugin_id").get<std::string>());
    shell->apply_layout_config({{"layout", {{"layout_mode", "voice"}, {"navigation", "none"}}}});
    auto draw = [&] {
        gui.frame([&] {
            shell->render_frame(1024, 768, .016);
        });
    };
    draw();
    draw();
    const auto* window = ImGui::FindWindowByName("##ui_status_line");
    ASSERT_TRUE(window);
    const UiTheme theme{shell->current_theme(), shell->current_theme_tokens()};
    const auto has_color = [&](const char* token) {
        const auto color = ImGui::ColorConvertFloat4ToU32(theme.color(token));
        return std::ranges::any_of(window->DrawList->VtxBuffer, [color](const auto& vertex) {
            return vertex.col == color;
        });
    };
    EXPECT_TRUE(has_color("warn"));
    EXPECT_FALSE(has_color("ok"));
    ImGui::GetIO().AddMousePosEvent(window->Pos.x + 20, window->Pos.y + 20);
    ImGui::GetIO().AddMouseButtonEvent(0, true);
    draw();
    ImGui::GetIO().AddMouseButtonEvent(0, false);
    draw();
    EXPECT_TRUE(submitted.empty());
    EXPECT_TRUE(payload.empty());
    EXPECT_FALSE(ImGui::FindWindowByName("##ui_shell_dock"));
    state["logged_in"] = true;
    state["user_id"] = "test-user";
    draw();
    EXPECT_TRUE(has_color("ok"));
    EXPECT_FALSE(has_color("warn"));
}
TEST(UiBuiltinRegression, OfflineChatEntryAndButtonRequestLocalHistoryExplicitly) {
    CpuImGui gui;
    ThemeCatalog themes(AGENTLUO_UI_TEST_CONFIG_DIR "/ui_themes.json");
    Json state{{"chat_ready", false}};
    auto bridge = test_bridge(state);
    std::string submitted;
    Json payload;
    bridge->submit = [&](const auto& action, const auto& args) {
        if (action == "chat.history") {
            submitted = action;
            payload = args;
        }
    };
    CapturedPlugins plugins;
    builtin::register_chat(plugins, bridge);
    auto& chat = plugins.entries.at("builtin.chat");
    chat.on_activate();
    EXPECT_EQ(submitted, "chat.history");
    EXPECT_TRUE(payload.at("local_only").get<bool>());
    submitted.clear();
    ImGuiWindow* window{};
    auto draw = [&] {
        gui.frame([&] {
            ImGui::SetNextWindowSize(ImVec2(600, 700));
            ImGui::Begin("local_history");
            window = ImGui::GetCurrentWindow();
            chat.custom_draw(themes.get("light_tianyi").tokens, 560, 650);
            ImGui::End();
        });
    };
    draw();
    ImGui::ActivateItemByID(window->GetID("本地"));
    draw();
    EXPECT_EQ(submitted, "chat.history");
    EXPECT_TRUE(payload.at("local_only").get<bool>());
    state["chat_ready"] = true;
    chat.on_activate();
    EXPECT_FALSE(payload.at("local_only").get<bool>());
}
TEST(UiBuiltinRegression, ExportFormUsesBackendSupportedZipFormat) {
    Json state = Json::object();
    CapturedPlugins plugins;
    builtin::register_settings(plugins, test_bridge(state));
    const auto schema = plugins.entries.at("builtin.settings").schema_provider();
    bool found = false;
    std::function<void(const Json&)> visit = [&](const Json& node) {
        if (node.is_object() && node.value("action", "") == "data.export") {
            for (const auto& field : node.at("fields"))
                if (field.at("id") == "format") {
                    EXPECT_EQ(field.at("value"), "zip");
                    found = true;
                }
        }
        if (node.is_structured())
            for (const auto& child : node)
                visit(child);
    };
    visit(schema);
    EXPECT_TRUE(found);
}
TEST(UiSchemaRegression, DynamicPathsAreBoundedAndExpireAfterGracePeriod) {
    CpuImGui gui;
    ThemeCatalog themes(AGENTLUO_UI_TEST_CONFIG_DIR "/ui_themes.json");
    UiSchemaRenderer renderer;
    auto draw = [&](Json schema, float seconds = .001f) {
        ImGui::GetIO().DeltaTime = seconds;
        gui.frame([&] {
            ImGui::Begin("schema_regression");
            renderer.render("dynamic", schema, themes.get("light_tianyi"), {});
            ImGui::End();
        });
    };
    for (int batch = 0; batch < 270; ++batch) {
        Json schema = Json::array();
        for (int item = 0; item < 16; ++item)
            schema.push_back({{"type", "input"}, {"id", std::to_string(batch * 16 + item)}, {"value", "draft"}});
        draw(std::move(schema));
    }
    const auto retained_count = renderer.input_state_count("dynamic");
    EXPECT_GT(retained_count, 0u);
    EXPECT_LT(retained_count, 4096u);
    EXPECT_LE(renderer.input_state_bytes("dynamic"), UiSchemaRenderer::kScopeStateBytes);
    draw(Json::array(), 60.f);
    EXPECT_EQ(renderer.input_state_count("dynamic"), retained_count);
    draw(Json::array(), 61.f);
    EXPECT_EQ(renderer.input_state_count("dynamic"), 0u);
    renderer.retain_scopes({});
    EXPECT_EQ(renderer.input_state_count("dynamic"), 0u);
}
TEST(UiMemoryBudget, RejectsLargeFieldsAndHiddenPayloadBeforeCopying) {
    const Json field{{"type", "input"}, {"value", std::string(kMaxUiFieldBytes + 1, 'x')}};
    EXPECT_FALSE(UiSchemaRenderer::validate(field));
    Json payload = Json::array();
    for (int index = 0; index < 4096; ++index)
        payload.push_back(index);
    EXPECT_FALSE(UiSchemaRenderer::validate({{"type", "button"}, {"payload", {{"hidden", payload}}}}));
    EXPECT_THROW(json_memory_cost(payload, kMaxUiDocumentBytes), std::length_error);
    Json spare_capacity = Json::array();
    spare_capacity.get_ref<Json::array_t&>().reserve(kMaxUiDocumentBytes / sizeof(Json) + 1);
    EXPECT_THROW(json_memory_cost(spare_capacity, kMaxUiDocumentBytes), std::length_error);
}
TEST(UiMemoryBudget, ActionReservationsIncludeExecutingJobsAndLastSharedCopy) {
    UiActionBudget budget;
    const Json payload{{"text", std::string(16000, 'x')}};
    std::vector<std::shared_ptr<void>> tickets;
    for (int index = 0; index < 64; ++index) {
        try {
            tickets.push_back(budget.reserve("test.action", payload));
        } catch (const std::length_error&) {
            break;
        }
    }
    ASSERT_FALSE(tickets.empty());
    EXPECT_LT(tickets.size(), 64u);
    EXPECT_THROW(budget.reserve("test.action", payload), std::length_error);
    auto executing = tickets.back();
    tickets.pop_back();
    EXPECT_THROW(budget.reserve("test.action", payload), std::length_error);
    executing.reset();
    EXPECT_NO_THROW(tickets.push_back(budget.reserve("test.action", payload)));
    tickets.clear();
    EXPECT_NO_THROW(budget.reserve("test.action", payload));
    EXPECT_THROW(budget.reserve(std::string(257, 'x'), Json::object()), std::length_error);
}
TEST(UiMemoryBudget, FailedReservationLeavesCapacityAndTicketOutlivesBudget) {
    std::shared_ptr<void> ticket;
    {
        UiByteBudget budget(4096, 1);
        EXPECT_THROW(budget.reserve(4097), std::length_error);
        ticket = budget.reserve(4096);
        EXPECT_THROW(budget.reserve(1), std::length_error);
    }
    EXPECT_NO_THROW(ticket.reset());
}
TEST_F(UiShellTest, PluginDirectoryOverflowPreservesLastGoodPluginsAndLayout) {
    const auto root = workspace.root / "config/ui_plugins";
    const auto make_manifest = [](const std::string& id) {
        return Json{{"plugin_id", id}, {"title", "Bounded"}, {"schema", {{"type", "text"}, {"text", "ok"}}}};
    };
    const auto path = root / "existing.json";
    std::ofstream(path) << make_manifest("bounded.existing").dump();
    ASSERT_EQ(shell->scan_declarative_plugins(), 1u);
    shell->set_plugin_order("bounded.existing", 123);
    const auto layout = shell->export_layout_config();
    for (std::size_t index = 0; index < kMaxUiPlugins; ++index)
        std::ofstream(root / ("overflow-" + std::to_string(index) + ".json"))
            << make_manifest("bounded." + std::to_string(index)).dump();
    EXPECT_EQ(shell->scan_declarative_plugins(), 0u);
    EXPECT_EQ(shell->list_plugins().size(), 1u);
    EXPECT_EQ(shell->export_layout_config(), layout);
    const auto oversized = root / "too-large.json";
    std::ofstream(oversized) << std::string(kMaxUiFileBytes + 1, ' ');
    EXPECT_FALSE(shell->load_declarative_plugin_file(oversized.string()));
    EXPECT_EQ(shell->list_plugins().size(), 1u);
    auto bad_manifest = make_manifest("bounded.bad");
    bad_manifest["schema"]["text"] = std::string(kMaxUiFieldBytes + 1, 'x');
    EXPECT_FALSE(shell->load_declarative_plugin_json(bad_manifest));
}
TEST_F(UiShellTest, OversizedLayoutPatchIsRejectedWithoutDroppingUnknownOverrides) {
    shell->apply_layout_config({{"plugins", {{"future.plugin", {{"visible", false}, {"order", 77}}}}}});
    const auto previous = shell->export_layout_config();
    EXPECT_THROW(shell->apply_layout_config({{"unrecognized", std::string(kMaxUiFieldBytes + 1, 'x')}}),
                 std::length_error);
    EXPECT_EQ(shell->export_layout_config(), previous);
    shell->save_layout_config();
    shell.reset();
    shell = std::make_unique<UiShellCore>(services, events, workspace.paths);
    EXPECT_EQ(shell->export_layout_config().at("plugins").at("future.plugin"),
              previous.at("plugins").at("future.plugin"));
}
TEST_F(UiShellTest, MissingPluginRootPreservesLastGoodSnapshotUntilCompleteScan) {
    Workspace fallback;
    const Json fallback_manifest{{"plugin_id", "root.fallback"}, {"title", "Fallback"}, {"schema", {{"type", "text"}}}};
    std::ofstream(fallback.root / "config/ui_plugins/fallback.json") << fallback_manifest.dump();
    ScopedCurrentPath current_path(fallback.root);
    const auto root = workspace.root / "config/ui_plugins";
    ASSERT_TRUE(std::filesystem::create_directories(workspace.root / "data/ui_plugins"));
    const Json manifest{{"plugin_id", "root.preserved"}, {"title", "Preserved"}, {"schema", {{"type", "text"}}}};
    std::ofstream(root / "preserved.json") << manifest.dump();
    ASSERT_EQ(shell->scan_declarative_plugins(), 1u);
    const auto plugins = shell->list_plugins();
    const auto layout = shell->export_layout_config();
    const auto moved = workspace.root / "unmounted_plugins";
    std::filesystem::rename(root, moved);
    ASSERT_FALSE(std::filesystem::exists(root));
    EXPECT_EQ(shell->scan_declarative_plugins(), 0u);
    EXPECT_EQ(shell->list_plugins(), plugins);
    EXPECT_EQ(shell->export_layout_config(), layout);
    EXPECT_FALSE(std::filesystem::exists(root));
    ASSERT_TRUE(std::filesystem::create_directory(root));
    ASSERT_TRUE(std::filesystem::is_empty(root));
    EXPECT_EQ(shell->scan_declarative_plugins(), 0u);
    EXPECT_TRUE(shell->list_plugins().empty());
    EXPECT_TRUE(std::filesystem::is_empty(root));
    EXPECT_TRUE(std::filesystem::exists(moved / "preserved.json"));
}
TEST_F(UiShellTest, MissingDataPluginRootPreservesAllRootsUntilCompleteScan) {
    const auto config_file = workspace.root / "config/ui_plugins/config.json";
    const auto root = workspace.root / "data/ui_plugins";
    ASSERT_TRUE(std::filesystem::create_directories(root));
    Json config_manifest{{"plugin_id", "root.config"}, {"title", "Config"}, {"schema", {{"type", "text"}}}};
    const Json data_manifest{{"plugin_id", "root.data"}, {"title", "Data"}, {"schema", {{"type", "text"}}}};
    std::ofstream(config_file) << config_manifest.dump();
    std::ofstream(root / "data.json") << data_manifest.dump();
    ASSERT_EQ(shell->scan_declarative_plugins(), 2u);
    const auto plugins = shell->list_plugins();
    const auto layout = shell->export_layout_config();
    const auto moved = workspace.root / "unmounted_data_plugins";
    std::filesystem::rename(root, moved);
    config_manifest["title"] = "Updated";
    std::ofstream(config_file) << config_manifest.dump();
    EXPECT_EQ(shell->scan_declarative_plugins(), 0u);
    EXPECT_EQ(shell->list_plugins(), plugins);
    EXPECT_EQ(shell->export_layout_config(), layout);
    EXPECT_FALSE(std::filesystem::exists(root));
    ASSERT_TRUE(std::filesystem::create_directory(root));
    ASSERT_TRUE(std::filesystem::is_empty(root));
    EXPECT_EQ(shell->scan_declarative_plugins(), 1u);
    ASSERT_EQ(shell->list_plugins().size(), 1u);
    EXPECT_EQ(status("root.config")["title"], "Updated");
    EXPECT_EQ(shell->scan_declarative_plugins(), 1u);
    ASSERT_TRUE(std::filesystem::remove(config_file));
    EXPECT_EQ(shell->scan_declarative_plugins(), 0u);
    EXPECT_TRUE(shell->list_plugins().empty());
}
TEST_F(UiShellTest, UnchangedLargeManifestCanBeRescannedWithoutReservingAnotherCopy) {
    Json blocks = Json::array();
    for (int index = 0; index < 340; ++index)
        blocks.push_back({{"type", "text"}, {"text", "bounded"}});
    const Json manifest{{"plugin_id", "large.stable"}, {"title", "Large"}, {"schema", {{"blocks", blocks}}}};
    const auto cost = json_memory_cost(manifest, kMaxUiDocumentBytes);
    ASSERT_GT(cost * 6, kMaxUiPluginBytes);
    ASSERT_LT(cost * 3 + 4096, kMaxUiPluginBytes);
    ASSERT_TRUE(shell->load_declarative_plugin_json(manifest));
    EXPECT_TRUE(shell->load_declarative_plugin_json(manifest));
    EXPECT_EQ(shell->list_plugins().size(), 1u);
}
TEST(UiSchemaRegression, ScopeAndTotalBytesStayBoundedWithoutEvictingRecentFields) {
    CpuImGui gui;
    ThemeCatalog themes(AGENTLUO_UI_TEST_CONFIG_DIR "/ui_themes.json");
    UiSchemaRenderer renderer;
    const Json schema{{"type", "input"}, {"id", "draft"}, {"value", std::string(10000, 'x')}};
    for (int scope = 0; scope < 40; ++scope)
        gui.frame([&] {
            ImGui::Begin("bounded_scopes");
            renderer.render("scope-" + std::to_string(scope), schema, themes.get("light_tianyi"), {});
            ImGui::End();
        });
    std::size_t total_bytes = 0;
    for (int scope = 0; scope < 40; ++scope) {
        const auto bytes = renderer.input_state_bytes("scope-" + std::to_string(scope));
        EXPECT_LE(bytes, UiSchemaRenderer::kScopeStateBytes);
        total_bytes += bytes;
    }
    EXPECT_EQ(renderer.input_state_count("scope-0"), 1u);
    EXPECT_GT(total_bytes, UiSchemaRenderer::kTotalStateBytes / 2);
    EXPECT_LE(total_bytes, UiSchemaRenderer::kTotalStateBytes);
}
TEST(UiSchemaRegression, RecentHiddenFieldKeepsEditedDraft) {
    CpuImGui gui;
    ThemeCatalog themes(AGENTLUO_UI_TEST_CONFIG_DIR "/ui_themes.json");
    UiSchemaRenderer renderer;
    const Json field = Json::array({{{"type", "input"}, {"id", "draft"}, {"value", ""}, {"action", "save"}}});
    ImVec2 position;
    Json received;
    auto draw = [&](const Json& schema) {
        gui.frame([&] {
            ImGui::SetNextWindowSize(ImVec2(500, 400));
            ImGui::Begin("schema_draft");
            renderer.render("draft", schema, themes.get("light_tianyi"), [&](const auto&, const auto& args) {
                received = args;
            });
            const auto minimum = ImGui::GetItemRectMin(), maximum = ImGui::GetItemRectMax();
            position = ImVec2((minimum.x + maximum.x) * .5f, (minimum.y + maximum.y) * .5f);
            ImGui::End();
        });
    };
    draw(field);
    draw(field);
    ImGui::GetIO().AddMousePosEvent(position.x, position.y);
    ImGui::GetIO().AddMouseButtonEvent(0, true);
    draw(field);
    draw(field);
    ImGui::GetIO().AddMouseButtonEvent(0, false);
    draw(field);
    ImGui::GetIO().AddInputCharactersUTF8("recent draft");
    draw(field);
    draw(field);
    draw(Json::array());
    draw(field);
    ImGui::GetIO().AddMousePosEvent(position.x, position.y);
    ImGui::GetIO().AddMouseButtonEvent(0, true);
    draw(field);
    draw(field);
    ImGui::GetIO().AddMouseButtonEvent(0, false);
    draw(field);
    ImGui::GetIO().AddKeyEvent(ImGuiKey_Enter, true);
    draw(field);
    ImGui::GetIO().AddKeyEvent(ImGuiKey_Enter, false);
    draw(field);
    EXPECT_EQ(received.value("value", ""), "recent draft");
}
TEST(UiBuiltinRegression, ChatUserScrollSurvivesFramesAndFullWindowReplacement) {
    CpuImGui gui;
    ThemeCatalog themes(AGENTLUO_UI_TEST_CONFIG_DIR "/ui_themes.json");
    Json state{{"messages", Json::array()}};
    for (int index = 1; index <= 200; ++index)
        state["messages"].push_back({{"uuid", std::to_string(index)}, {"text", "Message"}, {"role", "user"}});
    CapturedPlugins plugins;
    builtin::register_chat(plugins, test_bridge(state));
    auto& chat = plugins.entries.at("builtin.chat");
    auto draw = [&] {
        gui.frame([&] {
            ImGui::SetNextWindowPos(ImVec2(0, 0));
            ImGui::SetNextWindowSize(ImVec2(600, 700));
            ImGui::Begin("chat_scroll");
            chat.custom_draw(themes.get("light_tianyi").tokens, 560, 650);
            ImGui::End();
        });
    };
    ImGuiWindow* messages{};
    for (int frame = 0; frame < 5; ++frame)
        draw();
    for (auto* window : GImGui->Windows)
        if (window->ParentWindow == ImGui::FindWindowByName("chat_scroll") &&
            std::string(window->Name).find("/messages_") != std::string::npos)
            messages = window;
    ASSERT_TRUE(messages);
    ASSERT_GT(messages->ScrollMax.y, 100.f);
    ImGui::SetScrollY(messages, messages->ScrollMax.y);
    draw();
    draw();
    ImGui::GetIO().AddMousePosEvent(messages->Pos.x + 20, messages->Pos.y + 20);
    ImGui::GetIO().AddMouseWheelEvent(0, 5);
    draw();
    draw();
    const float scrolled = messages->Scroll.y;
    EXPECT_GT(messages->ScrollMax.y - scrolled, 10.f);
    draw();
    EXPECT_FLOAT_EQ(messages->Scroll.y, scrolled);
    state["messages"].erase(state["messages"].begin());
    state["messages"].push_back({{"uuid", "201"}, {"text", "New"}, {"role", "user"}});
    draw();
    draw();
    EXPECT_GT(messages->ScrollMax.y - messages->Scroll.y, 10.f);
    ImGui::SetScrollY(messages, messages->ScrollMax.y);
    draw();
    draw();
    state["messages"].erase(state["messages"].begin());
    state["messages"].push_back({{"uuid", "202"}, {"text", "Newer"}, {"role", "user"}});
    draw();
    draw();
    EXPECT_FLOAT_EQ(messages->Scroll.y, messages->ScrollMax.y);
}
TEST_F(UiShellTest, BuiltinProvidersRenderAllDrawersModalsAndOverlayInCpuContext) {
    using namespace agentluo::ui_shell::builtin;
    // 提供方仅读取桥接值；就绪标记避免在此 CPU 渲染检查中
    // 加载网络或设备模块。
    services.register_service<Presence<IChatService>>(std::make_shared<Presence<IChatService>>());
    services.register_service<Presence<IDynamicsService>>(std::make_shared<Presence<IDynamicsService>>());
    services.register_service<ILocalIpcService>(std::make_shared<ILocalIpcService>());
    services.register_service<Presence<IAuthService>>(std::make_shared<Presence<IAuthService>>());
    services.register_service<Presence<ICallService>>(std::make_shared<Presence<ICallService>>());
    Json state{{"messages", Json::array({{{"role", "assistant"}, {"uuid", "reply"}, {"text", "Hello"}}})},
               {"dynamics", {{"items", Json::array({{{"id", "post1"}, {"content", "Post"}}})}}},
               {"comments", {{"items", Json::array({{{"id", "c1"}, {"content", "Comment"}}})}}}};
    auto bridge = std::make_shared<UiAppBridge>();
    bridge->snapshot = [&] {
        return state;
    };
    bridge->has_service = [](const auto&) {
        return true;
    };
    bridge->submit = [](const auto&, const auto&) {
    };
    bridge->layout = [&] {
        return shell->export_layout_config();
    };
    bridge->plugins = [&] {
        return shell->list_plugins();
    };
    bridge->theme = [&] {
        return shell->current_theme();
    };
    const auto ids = register_all(*shell, bridge);
    EXPECT_EQ(ids.size(), 14u);
    CpuImGui gui;
    // 维护抽屉初始隐藏；显式打开以同时覆盖其解锁
    // 和锁定状态的渲染路径。
    for (const auto* id :
         {"builtin.chat", "builtin.dynamics", "builtin.sensors", "builtin.settings"}) {
        shell->open_drawer(id);
        for (int i = 0; i < 4; ++i)
            gui.frame([&] {
                shell->render_frame(1024, 768, .25);
            });
    }
    shell->close_drawer();
    shell->set_plugin_visible("builtin.auth", true);
    gui.frame([&] {
        shell->render_frame(1024, 768, .25);
    });
    state["agreement_required"] = true;
    state["agreement"] = {{"version", "v2"}, {"content", "Agreement text"}};
    gui.frame([&] {
        shell->render_frame(1024, 768, .25);
    });
    shell->set_plugin_visible("builtin.auth", false);
    shell->set_plugin_slot("builtin.call", UiSlot::Overlay);
    gui.frame([&] {
        shell->render_frame(1024, 768, .25);
    });
    // 语音优先布局：舞台组件停靠短边，轮播
    // 仅提供背后有真实数据的卡片。
    shell->apply_layout_config({{"layout", {{"layout_mode", "voice"}, {"navigation", "none"}}}});
    state["sensors"] = {{"temperature", {{"celsius", 23.5}}}, {"humidity", {{"percent", 46}}}};
    state["unread_count"] = 2;
    for (int i = 0; i < 4; ++i)
        gui.frame([&] {
            shell->render_frame(1024, 768, .25);
        });
    for (int i = 0; i < 4; ++i)
        gui.frame([&] {
            shell->render_frame(800, 1280, .25);
        });
    state["agent_state"] = "listening";
    gui.frame([&] {
        shell->render_frame(1024, 768, .25);
    });
    EXPECT_GT(shell->stage_bounds().height, 768.f * 0.55f);
    shell->apply_layout_config({{"layout", {{"layout_mode", "rail"}, {"navigation", "dock"}}}});
    for (const auto& id : ids)
        shell->unregister_plugin(id);
    EXPECT_TRUE(shell->list_plugins().empty());
}
}
