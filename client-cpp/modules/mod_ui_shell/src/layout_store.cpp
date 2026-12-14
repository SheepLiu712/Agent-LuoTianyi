/**
 * 依赖公共布局值类型与私有文件工具，实现布局合并校验、预设及事务式持久化。
 */
#include <agentluo/contracts/json.hpp>
#include <agentluo/contracts/ui_layout.hpp>
#include <agentluo/support/private_file.hpp>
#include <fstream>
#include <stdexcept>
#include <string>
#include <ui_shell/layout_store.hpp>
#include <ui_shell/memory_budget.hpp>
#include <utility>
#include <vector>

namespace agentluo::ui_shell {
std::filesystem::path ui_config_path(const RuntimePaths& paths, const char* filename) {
    std::vector<std::filesystem::path> roots;
    if (!paths.config_dir.empty()) {
        const std::filesystem::path config(paths.config_dir);
        roots.push_back(config);
        if (config.filename() == "profiles")
            roots.push_back(config.parent_path());
    }
#ifdef AGENTLUO_UI_CONFIG_DIR
    roots.emplace_back(AGENTLUO_UI_CONFIG_DIR);
#endif
    roots.emplace_back("config");
    for (const auto& root : roots) {
        auto candidate = root / filename;
        std::error_code error_code;
        if (std::filesystem::exists(candidate, error_code))
            return candidate;
    }
    return roots.front() / filename;
}
namespace {
Json initial_document() {
    Json layout = UiLayoutConfig{};
    const auto auto_theme = layout["auto_theme_from_light_sensor"];
    const auto lux = layout["light_sensor_dark_threshold_lux"];
    layout.erase("auto_theme_from_light_sensor");
    layout.erase("light_sensor_dark_threshold_lux");
    return {
        {"theme", "light_tianyi"},
        {"layout", layout},
        {"auto_theme_from_light_sensor", auto_theme},
        {"light_sensor_dark_threshold_lux", lux},
        {"plugins", Json::object()},
        {"presets",
         {{"voice", {{"layout", {{"layout_mode", "voice"}, {"navigation", "none"}, {"drawer_dodge_stage", true}}}}},
          {"rail_left", {{"layout", {{"dock_position", "left"}, {"stage_scale", 1.0}}}}},
          {"bottom_dock", {{"layout", {{"dock_position", "bottom"}, {"stage_scale", 1.0}}}}},
          {"zen",
           {{"layout", {{"dock_position", "bottom"}, {"stage_scale", 1.12}}}, {"visible_plugins", Json::array()}}}}}};
}
void validate_plugin(const Json& value) {
    if (!value.is_object())
        throw std::invalid_argument("plugin layout must be an object");
    if (value.contains("slot"))
        (void)value.at("slot").get<UiSlot>();
    if (value.contains("visible"))
        (void)value.at("visible").get<bool>();
    if (value.contains("order"))
        (void)value.at("order").get<int>();
}
} // 匿名命名空间
Json LayoutStore::merge_and_validate(const Json& current, const Json& patch) {
    if (!patch.is_object())
        throw std::invalid_argument("layout configuration must be an object");
    (void)json_memory_cost(patch, kMaxUiDocumentBytes);
    auto next = current;
    next.merge_patch(patch);
    (void)json_memory_cost(next, kMaxUiDocumentBytes);
    for (const auto* key : {"theme", "layout", "plugins", "presets"})
        if (!next.contains(key))
            throw std::invalid_argument(std::string("missing UI configuration field: ") + key);
    if (!next.at("theme").is_string() || next.at("theme").get<std::string>().empty())
        throw std::invalid_argument("theme must be a nonempty ID");
    UiLayoutConfig layout;
    from_json(next.at("layout"), layout);
    from_json(Json{{"auto_theme_from_light_sensor", next.at("auto_theme_from_light_sensor")},
                   {"light_sensor_dark_threshold_lux", next.at("light_sensor_dark_threshold_lux")}}, layout);
    Json all = layout;
    next["auto_theme_from_light_sensor"] = all["auto_theme_from_light_sensor"];
    next["light_sensor_dark_threshold_lux"] = all["light_sensor_dark_threshold_lux"];
    all.erase("auto_theme_from_light_sensor");
    all.erase("light_sensor_dark_threshold_lux");
    next["layout"] = std::move(all);
    if (!next.at("plugins").is_object() || !next.at("presets").is_object())
        throw std::invalid_argument("plugins and presets must be objects");
    for (const auto& [id, value] : next["plugins"].items()) {
        if (id.empty())
            throw std::invalid_argument("empty plugin ID in layout");
        validate_plugin(value);
    }
    if (next.contains("visible_plugins")) {
        const auto& list = next["visible_plugins"];
        if (!list.is_array())
            throw std::invalid_argument("visible_plugins must be an array");
        for (const auto& id : list)
            (void)id.get<std::string>();
    }
    for (const auto& [name, preset] : next["presets"].items()) {
        if (name.empty() || !preset.is_object() || preset.contains("presets"))
            throw std::invalid_argument("invalid UI preset: " + name);
        auto baseline = next;
        baseline["presets"] = Json::object();
        (void)merge_and_validate(baseline, preset);
    }
    (void)json_memory_cost(next, kMaxUiDocumentBytes);
    return next;
}
LayoutStore::LayoutStore(const RuntimePaths& paths, const std::string& default_preset) : document_(initial_document()) {
    const auto config = ui_config_path(paths, "ui_layout.json");
    if (!paths.data_dir.empty())
        save_path_ = std::filesystem::path(paths.data_dir) / "ui_layout.json";
    std::vector<std::filesystem::path> candidates{config};
    if (!save_path_.empty() && save_path_ != config)
        candidates.push_back(save_path_);
    for (const auto& path : candidates) {
        try {
            std::ifstream input(path);
            if (input) {
                auto patch = read_ui_json(path);
                if (path != config && patch.is_object())
                    patch.erase("presets");
                document_ = merge_and_validate(document_, patch);
            }
        } catch (const std::exception& error) {
            last_error_ = path.string() + ": " + error.what();
        }
        if (path == config) {
            defaults_ = document_;
            if (!default_preset.empty())
                apply_preset(default_preset);
        }
    }
    saved_ = document_;
}
Json LayoutStore::snapshot() const {
    std::lock_guard lock(mutex_);
    return document_;
}
UiLayoutConfig LayoutStore::layout() const {
    std::lock_guard lock(mutex_);
    UiLayoutConfig value;
    from_json(document_.at("layout"), value);
    value.auto_theme_from_light_sensor = document_.at("auto_theme_from_light_sensor").get<bool>();
    value.light_sensor_dark_threshold_lux = document_.at("light_sensor_dark_threshold_lux").get<double>();
    return value;
}
bool LayoutStore::dirty() const {
    std::lock_guard lock(mutex_);
    return document_ != saved_;
}
std::string LayoutStore::last_error() const {
    std::lock_guard lock(mutex_);
    return last_error_;
}
void LayoutStore::apply(const Json& patch) {
    std::lock_guard lock(mutex_);
    document_ = merge_and_validate(document_, patch);
}
void LayoutStore::set_plugin(const std::string& id, const Json& patch) {
    if (id.empty())
        throw std::invalid_argument("empty plugin ID");
    if (!patch.is_object())
        throw std::invalid_argument("plugin layout patch must be an object");
    if (id.size() > 256)
        throw std::length_error("UI plugin ID exceeds byte budget");
    (void)json_memory_cost(patch, kMaxUiDocumentBytes);
    std::lock_guard lock(mutex_);
    document_ = merge_and_validate(document_, {{"plugins", {{id, patch}}}});
}
void LayoutStore::apply_preset(const std::string& name) {
    std::lock_guard lock(mutex_);
    const auto& presets = document_.at("presets");
    if (!presets.contains(name))
        throw std::invalid_argument("unknown UI layout preset: " + name);
    auto next = document_;
    next["layout"] = defaults_.at("layout");
    if (presets.at(name).contains("visible_plugins") && presets.at(name)["visible_plugins"].is_array())
        for (auto& [id, config] : next["plugins"].items()) {
            (void)id;
            config.erase("visible");
        }
    document_ = merge_and_validate(next, presets.at(name));
}
void LayoutStore::save() {
    std::lock_guard lock(mutex_);
    try {
        if (save_path_.empty())
            throw std::runtime_error("configure RuntimePaths.data_dir before saving UI layout");
        auto persisted = document_;
        persisted.erase("presets");
        auto bytes = persisted.dump(2) + "\n";
        if (bytes.size() > kMaxUiFileBytes)
            throw std::length_error("saved UI layout exceeds file byte budget");
        private_file::write(save_path_, bytes);
        saved_ = document_;
        last_error_.clear();
    } catch (const std::exception& error) {
        last_error_ = error.what();
        throw;
    }
}
void LayoutStore::discard() {
    std::lock_guard lock(mutex_);
    document_ = saved_;
}
} // 命名空间 agentluo::ui_shell
