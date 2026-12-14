/**
 * 依赖 GoogleTest 与 JSON 配置，验证发布 profile 的模块集合和启用形态。
 */
#include <gtest/gtest.h>
#include <nlohmann/json.hpp>

#include <cerrno>
#include <chrono>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <set>
#include <stdexcept>
#include <string>
#include <vector>

#if defined(__linux__)
#include <sys/wait.h>
#include <unistd.h>
#endif

namespace {
using Json = nlohmann::json;
using ModuleIds = std::set<std::string>;

const std::filesystem::path source_root{AGENTLUO_TEST_SOURCE_DIR};
const std::filesystem::path binary_root{AGENTLUO_TEST_BINARY_DIR};

Json read_profile_copy(const std::filesystem::path& path) {
    std::ifstream input(path);
    if (!input)
        throw std::runtime_error("Cannot open profile copy: " + path.generic_string());
    return Json::parse(input);
}

Json expected_build_profile(Json source, const std::filesystem::path& filename) {
    for (auto& item : source.at("modules")) {
        const auto id = item.at("id").get<std::string>();
        if ((id == "debug_panel" && !AGENTLUO_TEST_PANEL_ENABLED) ||
            (id == "input_touch" && !AGENTLUO_TEST_TOUCH_ENABLED))
            item["enabled"] = false;
        // The pre-existing speaker codec override is independent of the panel option.
        if (filename == "headless-speaker.json" && id == "codec_ffmpeg")
            item["enabled"] = bool(AGENTLUO_TEST_CODEC_ENABLED);
    }
    return source;
}

Json read_json(const std::filesystem::path& relative_path) {
    std::ifstream input(source_root / relative_path);
    if (!input)
        throw std::runtime_error("Cannot open JSON: " + relative_path.generic_string());
    return Json::parse(input);
}

Json read_profile(const std::string& name) {
    auto profile = read_json(std::filesystem::path("config/profiles") / (name + ".json"));
    EXPECT_TRUE(profile.is_object());
    EXPECT_EQ(profile.at("profile").get<std::string>(), name);
    EXPECT_TRUE(profile.at("modules").is_array());
    return profile;
}

ModuleIds module_ids(const Json& profile, bool enabled_only = false) {
    ModuleIds ids;
    ModuleIds declared;
    for (const auto& item : profile.at("modules")) {
        const auto id = item.at("id").get<std::string>();
        EXPECT_FALSE(id.empty());
        EXPECT_TRUE(declared.insert(id).second) << "Duplicate module: " << id;
        EXPECT_TRUE(item.at("config").is_object()) << id;
        if (!enabled_only || item.value("enabled", true))
            ids.insert(id);
    }
    return ids;
}

const Json& find_module(const Json& profile, const std::string& id) {
    for (const auto& item : profile.at("modules")) {
        if (item.at("id").get<std::string>() == id)
            return item;
    }
    throw std::runtime_error("Missing module: " + id);
}

const Json& find_preset(const Json& presets, const std::string& name) {
    for (const auto& preset : presets) {
        if (preset.at("name").get<std::string>() == name)
            return preset;
    }
    throw std::runtime_error("Missing preset: " + name);
}

Json cache_variables(const Json& presets, const std::string& name) {
    const auto& preset = find_preset(presets, name);
    auto variables = Json::object();
    if (preset.contains("inherits")) {
        variables = cache_variables(presets, preset.at("inherits").get<std::string>());
    }
    variables.update(preset.value("cacheVariables", Json::object()));
    return variables;
}

class ReleaseProfile : public testing::TestWithParam<const char*> {};

TEST_P(ReleaseProfile, ModuleSetsRetainPairingAndUi) {
    const auto profile = read_profile(GetParam());
    const ModuleIds expected{
        "pairing", "auth",          "sync_sqlite",  "sync_memory",  "chat_ws",   "dynamics",    "codec_ffmpeg",
        "audio",   "call",       "display_sdl2", "input_touch", "live2d",       "ui_shell", "debug_panel", "local_ipc",   "preferences",
        "avatars", "data_transfer", "client_llm",   "audio_replay", "local_ux",  "diagnostics", "device_health"};
    EXPECT_EQ(module_ids(profile), expected);
    auto enabled = expected;
    enabled.erase("sync_memory");
    EXPECT_EQ(module_ids(profile, true), enabled);
}

TEST_P(ReleaseProfile, DisplayIsRealAndGuiProfileResolvesFromRepository) {
    const std::string name = GetParam();
    const auto profile = read_profile(name);
    const auto& display = find_module(profile, "display_sdl2");
    EXPECT_TRUE(display.value("enabled", true));
    EXPECT_EQ(display.at("config").at("headless_test"), Json(false));
    if (name != "tspi3m-dev")
        EXPECT_EQ(display.at("config").at("borderless"), Json(true));
    const auto& gui = find_module(profile, "ui_shell");
    EXPECT_TRUE(gui.value("enabled", true));
    const std::filesystem::path path = gui.at("config").at("profile_path").get<std::string>();
    ASSERT_FALSE(path.empty());
    ASSERT_TRUE(path.is_relative());
    ASSERT_TRUE(std::filesystem::is_regular_file(source_root / path));
    EXPECT_EQ(read_json(path), profile);
}

TEST_P(ReleaseProfile, BuildCopyHonorsIndependentPanelOptionWithoutChangingProductDefault) {
    const auto relative = std::filesystem::path("config/profiles") / (std::string(GetParam()) + ".json");
    const auto source = read_json(relative);
    const auto built = read_profile_copy(binary_root / relative);
    EXPECT_EQ(find_module(source, "debug_panel").at("enabled"), Json(true));
    EXPECT_EQ(find_module(built, "debug_panel").at("enabled"), Json(bool(AGENTLUO_TEST_PANEL_ENABLED)));
    EXPECT_EQ(built, expected_build_profile(source, relative.filename()));
}

INSTANTIATE_TEST_SUITE_P(Tspi3m, ReleaseProfile, testing::Values("tspi3m-release", "tspi3m-voice", "tspi3m-dev"));

TEST(ReleaseProfileConfig, DefaultAndSiblingBuildProfilesOnlyApplyAuthorizedOverrides) {
    const std::filesystem::path relative{AGENTLUO_TEST_DEFAULT_PROFILE};
    ASSERT_TRUE(relative.is_relative());
    ASSERT_EQ(relative.parent_path(), std::filesystem::path("config/profiles"));
    const auto directory = binary_root / relative.parent_path();
    const auto resolved_directory = std::filesystem::canonical(directory);
    ASSERT_EQ(resolved_directory, std::filesystem::canonical(binary_root) / relative.parent_path());
    const auto source = read_json(relative);
    EXPECT_EQ(read_profile_copy(binary_root / relative), expected_build_profile(source, relative.filename()));
    std::set<std::filesystem::path> built_names;
    for (const auto& entry : std::filesystem::directory_iterator(directory)) {
        if (entry.path().extension() != ".json")
            continue;
        SCOPED_TRACE(entry.path().generic_string());
        ASSERT_FALSE(entry.is_symlink());
        ASSERT_EQ(std::filesystem::canonical(entry.path()).parent_path(), resolved_directory);
        built_names.insert(entry.path().filename());
        const auto original = read_json(relative.parent_path() / entry.path().filename());
        const auto built = read_profile_copy(entry.path());
        EXPECT_EQ(built, expected_build_profile(original, entry.path().filename()));
        if (!AGENTLUO_TEST_PANEL_ENABLED)
            for (const auto& item : built.at("modules"))
                if (item.at("id") == "debug_panel")
                    EXPECT_EQ(item.at("enabled"), Json(false));
    }
    std::set<std::filesystem::path> source_names;
    for (const auto& entry : std::filesystem::directory_iterator(source_root / relative.parent_path()))
        if (entry.path().extension() == ".json")
            source_names.insert(entry.path().filename());
    EXPECT_EQ(built_names, source_names);
}

TEST(ReleaseProfileConfig, VoiceRetainsReleaseModuleConfiguration) {
    const auto release = read_profile("tspi3m-release");
    const auto voice = read_profile("tspi3m-voice");
    for (const auto& item : release.at("modules")) {
        const auto id = item.at("id").get<std::string>();
        auto voice_item = find_module(voice, id);
        if (id == "ui_shell") {
            EXPECT_TRUE(item.value("enabled",true));
            EXPECT_TRUE(voice_item.value("enabled",true));
            ASSERT_EQ(voice_item.at("config").at("default_layout_preset"),"voice");
            const auto layout=read_json("config/ui_layout.json").at("presets").at("voice").at("layout");
            EXPECT_EQ(layout.at("layout_mode"),"voice");
            EXPECT_EQ(layout.at("navigation"),"none");
            EXPECT_EQ(layout.at("drawer_dodge_stage"),true);
            voice_item["config"].erase("default_layout_preset");
            voice_item["config"]["profile_path"] = item.at("config").at("profile_path");
        }
        EXPECT_EQ(voice_item, item) << id;
    }
}

TEST(ReleaseProfileConfig, ReleaseAndVoicePresetsEnableMatchingBuilds) {
    const auto presets = read_json("CMakePresets.json");
    EXPECT_TRUE(std::filesystem::is_directory(source_root / "modules/mod_ui_shell"));
    for (const std::string name : {"tspi3m-release", "tspi3m-voice"}) {
        SCOPED_TRACE(name);
        const auto variables = cache_variables(presets.at("configurePresets"), name);
        EXPECT_EQ(variables.at("CMAKE_BUILD_TYPE").get<std::string>(), "Release");
        EXPECT_EQ(variables.at("AGENTLUO_DEFAULT_PROFILE").get<std::string>(), "config/profiles/" + name + ".json");
        for (const auto* key : {"AGENTLUO_DYNAMIC_MODULES",
                                "AGENTLUO_BUILD_TESTS",
                                "ENABLE_MOD_UI_SHELL", "ENABLE_MOD_DEBUG_PANEL",
                                "ENABLE_MOD_DISPLAY_SDL2", "ENABLE_MOD_INPUT_TOUCH",
                                "ENABLE_MOD_LIVE2D",
                                "ENABLE_MOD_PAIRING"}) {
            EXPECT_EQ(variables.at(key).get<std::string>(), "ON") << key;
        }
        const auto& preset = find_preset(presets.at("configurePresets"), name);
        EXPECT_EQ(preset.at("binaryDir").get<std::string>(), "${sourceDir}/build/" + name);
        const auto& build = find_preset(presets.at("buildPresets"), name);
        EXPECT_EQ(build.at("configurePreset").get<std::string>(), name);
    }
}

TEST(ReleaseProfileConfig, HeadlessSpeakerKeepsGraphicsDisabled) {
    const auto profile = read_profile("headless-speaker");
    const auto ids = module_ids(profile);
    EXPECT_FALSE(ids.contains("ui_shell"));
    EXPECT_FALSE(ids.contains("debug_panel"));
    EXPECT_FALSE(ids.contains("display_sdl2"));
    EXPECT_FALSE(ids.contains("input_touch"));
    EXPECT_FALSE(ids.contains("live2d"));
    EXPECT_TRUE(module_ids(profile, true).contains("pairing"));
    const auto presets = read_json("CMakePresets.json");
    for (const auto* name : {"headless-speaker", "linux-headless", "linux-audio", "minimal-pcm-speaker"}) {
        SCOPED_TRACE(name);
        const auto variables = cache_variables(presets.at("configurePresets"), name);
        for (const auto* key : {"ENABLE_MOD_UI_SHELL", "ENABLE_MOD_DEBUG_PANEL", "ENABLE_MOD_DISPLAY_SDL2", "ENABLE_MOD_INPUT_TOUCH", "ENABLE_MOD_LIVE2D"}) {
            EXPECT_EQ(variables.at(key).get<std::string>(), "OFF") << key;
        }
    }
}

TEST(ReleaseProfileConfig, Arm64DesktopUsesTargetArchitectureAndReleaseProfile) {
    const auto presets = read_json("CMakePresets.json");
    for (const std::string distribution : {"debian", "ubuntu", "arch"}) {
        const auto name = distribution + "-arm64-desktop";
        SCOPED_TRACE(name);
        const auto variables = cache_variables(presets.at("configurePresets"), name);
        EXPECT_EQ(variables.at("AGENTLUO_EXPECT_PROCESSOR").get<std::string>(), "arm64");
        EXPECT_EQ(variables.at("AGENTLUO_DEFAULT_PROFILE").get<std::string>(), "config/profiles/tspi3m-release.json");
        for (const auto* key :
             {"ENABLE_MOD_DISPLAY_SDL2", "ENABLE_MOD_INPUT_TOUCH", "ENABLE_MOD_LIVE2D", "ENABLE_MOD_UI_SHELL", "ENABLE_MOD_DEBUG_PANEL", "ENABLE_MOD_PAIRING"}) {
            EXPECT_EQ(variables.at(key).get<std::string>(), "ON") << key;
        }
        EXPECT_EQ(find_preset(presets.at("buildPresets"), name).at("configurePreset").get<std::string>(), name);
    }
}

TEST(ReleaseProfileConfig, SamplesAreSeparateFromProductionProfiles) {
    const auto dummy = read_json("examples/config/dummy-modules.json");
    ModuleIds dummy_ids;
    for (const auto& item : dummy.at("modules"))
        dummy_ids.insert(item.at("id").get<std::string>());
    EXPECT_EQ(dummy_ids, (ModuleIds{"dummy_consumer", "dummy_provider"}));
    const auto pomodoro = read_json("examples/ui_plugins/example_pomodoro.json");
    EXPECT_EQ(pomodoro.at("plugin_id").get<std::string>(), "thirdparty.pomodoro");
    const std::filesystem::path default_profile{AGENTLUO_TEST_DEFAULT_PROFILE};
    EXPECT_TRUE(std::filesystem::is_regular_file(source_root / default_profile));
    EXPECT_EQ(default_profile.parent_path(), std::filesystem::path("config/profiles"));
    for (const auto& entry : std::filesystem::directory_iterator(source_root / "config/profiles")) {
        if (entry.path().extension() != ".json")
            continue;
        SCOPED_TRACE(entry.path().generic_string());
        const auto profile = read_json(entry.path());
        for (const auto& item : profile.at("modules")) {
            const auto id = item.at("id").get<std::string>();
            EXPECT_FALSE(id.starts_with("dummy_")) << id;
        }
    }
}

#if defined(__linux__)
class ReleaseProfileInstall : public testing::Test {
  protected:
    std::filesystem::path stage;
    bool owns_stage{false};

    void SetUp() override {
        const auto suffix = std::to_string(std::chrono::steady_clock::now().time_since_epoch().count());
        stage = std::filesystem::temp_directory_path() / ("agentluo-r06-install-" + suffix);
        owns_stage = std::filesystem::create_directory(stage);
        ASSERT_TRUE(owns_stage);
    }

    void TearDown() override {
        if (!owns_stage)
            return;
        const auto temporary_root = std::filesystem::weakly_canonical(std::filesystem::temp_directory_path());
        const auto resolved = std::filesystem::weakly_canonical(stage);
        if (resolved.parent_path() != temporary_root ||
            !resolved.filename().string().starts_with("agentluo-r06-install-"))
            return;
        std::error_code error;
        std::filesystem::remove_all(resolved, error);
        EXPECT_FALSE(error) << error.message();
    }
};

TEST_F(ReleaseProfileInstall, DefaultInstallRetainsConfigAndExcludesSamples) {
    // Exercise the generated production install rules, including all components.
    std::vector<std::string> arguments{AGENTLUO_TEST_CMAKE_COMMAND, "-E", "env", "--unset=DESTDIR",
                                       AGENTLUO_TEST_CMAKE_COMMAND, "--install", AGENTLUO_TEST_BINARY_DIR,
                                       "--prefix", stage.string()};
    if (std::string(AGENTLUO_TEST_BUILD_CONFIG).size() != 0) {
        arguments.emplace_back("--config");
        arguments.emplace_back(AGENTLUO_TEST_BUILD_CONFIG);
    }
    std::vector<char*> argv;
    for (auto& argument : arguments)
        argv.push_back(argument.data());
    argv.push_back(nullptr);
    const auto child = fork();
    ASSERT_GE(child, 0);
    if (child == 0) {
        execv(argv.front(), argv.data());
        _exit(127);
    }
    int status = 0;
    pid_t waited;
    do {
        waited = waitpid(child, &status, 0);
    } while (waited == -1 && errno == EINTR);
    ASSERT_EQ(waited, child);
    ASSERT_TRUE(WIFEXITED(status));
    ASSERT_EQ(WEXITSTATUS(status), 0) << "Production staging install failed";

    const std::filesystem::path app{AGENTLUO_TEST_APP_PATH};
    EXPECT_EQ(app.filename(), "agentluo-cpp");
    EXPECT_TRUE(std::filesystem::is_regular_file(app));
    const auto installed_app = stage / AGENTLUO_TEST_INSTALL_BINDIR / app.filename();
    EXPECT_TRUE(std::filesystem::is_regular_file(installed_app));
    EXPECT_FALSE(std::filesystem::is_symlink(installed_app));
    const auto config = stage / AGENTLUO_TEST_INSTALL_DATADIR / "agentluo";
    for (const auto& entry : std::filesystem::directory_iterator(source_root / "config/profiles")) {
        if (entry.path().extension() == ".json") {
            const auto installed = config / "profiles" / entry.path().filename();
            ASSERT_TRUE(std::filesystem::is_regular_file(installed));
            EXPECT_EQ(read_profile_copy(installed),
                      read_profile_copy(binary_root / "config/profiles" / entry.path().filename()));
        }
    }
    const std::filesystem::path default_profile{AGENTLUO_TEST_DEFAULT_PROFILE};
    EXPECT_TRUE(std::filesystem::is_regular_file(config / "profiles" / default_profile.filename()));
    if (AGENTLUO_TEST_UI_ENABLED) {
        EXPECT_TRUE(std::filesystem::is_regular_file(config / "ui_layout.json"));
        EXPECT_TRUE(std::filesystem::is_regular_file(config / "ui_themes.json"));
        EXPECT_TRUE(std::filesystem::is_directory(config / "ui_plugins"));
    }
    for (const auto& entry : std::filesystem::recursive_directory_iterator(stage)) {
        const auto name = entry.path().filename().string();
        EXPECT_NE(name, "example_pomodoro.json") << entry.path();
        EXPECT_NE(name, "dummy-modules.json") << entry.path();
        EXPECT_NE(name, "modules.json") << entry.path();
    }
}
#endif
} // 匿名命名空间
