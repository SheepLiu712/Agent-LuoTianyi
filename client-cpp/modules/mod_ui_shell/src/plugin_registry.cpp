#include "shell_internal.hpp"
#include <agentluo/contracts/display.hpp>
namespace agentluo::ui_shell {
using namespace detail;
void retire(const std::shared_ptr<Entry>& entry) {
    // 等待在途回调时不得持有注册表/配置锁。
    std::lock_guard lock(entry->execution_);
    entry->active_ = false;
}
bool backend_ready(const ServiceRegistry& services, const UiPluginDescriptor& descriptor) {
    return std::all_of(descriptor.required_services.begin(), descriptor.required_services.end(), [&](const auto& id) {
        return services.contains(id);
    });
}
bool requested_visibility(const Json& document, const UiPluginDescriptor& plugin_descriptor) {
    if (!plugin_descriptor.allow_hide)
        return true;
    const auto& plugins = document.at("plugins");
    // 各插件的显式选择覆盖预设的全局可见性过滤规则。
    if (plugins.contains(plugin_descriptor.plugin_id) && plugins[plugin_descriptor.plugin_id].contains("visible"))
        return plugins[plugin_descriptor.plugin_id]["visible"].get<bool>();
    if (document.contains("visible_plugins")) {
        const auto& ids = document["visible_plugins"];
        return std::find(ids.begin(), ids.end(), Json(plugin_descriptor.plugin_id)) != ids.end();
    }
    return plugin_descriptor.default_visible;
}
PluginView view(const std::shared_ptr<Entry>& entry, const Json& document, const ServiceRegistry& services) {
    const auto& plugin_descriptor = entry->descriptor_;
    auto slot = plugin_descriptor.slot;
    auto order = plugin_descriptor.order;
    const auto& plugins = document.at("plugins");
    if (plugins.contains(plugin_descriptor.plugin_id)) {
        const auto& overrides = plugins[plugin_descriptor.plugin_id];
        if (overrides.contains("slot"))
            slot = overrides["slot"].get<UiSlot>();
        order = overrides.value("order", order);
    }
    const auto& layout = document.at("layout");
    const bool suppress_auth = plugin_descriptor.plugin_id == "builtin.auth" && layout.at("layout_mode") == "voice" &&
                               layout.at("navigation") == "none";
    return {entry,
            slot,
            order,
            requested_visibility(document, plugin_descriptor),
            backend_ready(services, plugin_descriptor),
            !suppress_auth};
}
void check_descriptor(const UiPluginDescriptor& plugin_descriptor) {
    if (plugin_descriptor.plugin_id.empty() || plugin_descriptor.title.empty())
        throw std::invalid_argument("UI plugin needs plugin_id and title");
    if (plugin_descriptor.plugin_id.size() > 192 || plugin_descriptor.title.size() > 256 ||
        plugin_descriptor.icon.size() > 256 || plugin_descriptor.source.size() > 256 ||
        plugin_descriptor.required_services.size() > 64 || plugin_descriptor.optional_services.size() > 64)
        throw std::length_error("UI plugin descriptor exceeds byte budget");
    (void)ui_slot_name(plugin_descriptor.slot);
    for (const auto& id : plugin_descriptor.required_services)
        if (id.empty() || id.size() > 256)
            throw std::invalid_argument("empty required service ID");
    for (const auto& id : plugin_descriptor.optional_services)
        if (id.empty() || id.size() > 256)
            throw std::invalid_argument("empty optional service ID");
}
std::shared_ptr<Entry> UiShellCore::Impl::require(const std::string& id) const {
    auto iterator = state_->plugins_.find(id);
    if (iterator == state_->plugins_.end())
        throw std::invalid_argument("unknown UI plugin: " + id);
    return iterator->second;
}
std::vector<PluginView> UiShellCore::Impl::views(const Json& document) const {
    std::vector<PluginView> result;
    for (const auto& [id, entry] : state_->plugins_) {
        (void)id;
        result.push_back(view(entry, document, services_));
    }
    std::sort(result.begin(), result.end(), [](const auto& left_plugin, const auto& right_plugin) {
        return left_plugin.order != right_plugin.order
                   ? left_plugin.order < right_plugin.order
                   : left_plugin.entry->descriptor_.plugin_id < right_plugin.entry->descriptor_.plugin_id;
    });
    return result;
}
UiPluginDescriptor UiShellCore::Impl::declarative_descriptor(const Json& manifest) {
    UiPluginDescriptor plugin_descriptor;
    plugin_descriptor.plugin_id = manifest.at("plugin_id").get<std::string>();
    plugin_descriptor.title = manifest.at("title").get<std::string>();
    plugin_descriptor.icon = manifest.value("icon", std::string{});
    plugin_descriptor.slot = manifest.value("slot", UiSlot::DockDrawer);
    plugin_descriptor.order = manifest.value("order", 100);
    plugin_descriptor.default_visible = manifest.value("default_visible", true);
    plugin_descriptor.allow_hide = manifest.value("allow_hide", true);
    plugin_descriptor.hero = manifest.value("hero", false);
    plugin_descriptor.source = manifest.value("source", std::string("thirdparty_json"));
    plugin_descriptor.required_services = manifest.value("required_services", std::vector<std::string>{});
    plugin_descriptor.optional_services = manifest.value("optional_services", std::vector<std::string>{});
    const auto& schema = manifest.at("schema");
    std::string error;
    if (!UiSchemaRenderer::validate(schema, &error))
        throw std::invalid_argument(error);
    const auto shared_schema = std::make_shared<const Json>(schema);
    plugin_descriptor.schema_provider = [shared_schema] {
        return *shared_schema;
    };
    const auto badge = manifest.value("badge", std::string{}),
               hud = manifest.value("hud_text", plugin_descriptor.title);
    plugin_descriptor.badge_provider = [badge] {
        return badge;
    };
    plugin_descriptor.hud_text_provider = [hud] {
        return hud;
    };
    const auto id = plugin_descriptor.plugin_id;
    auto* bus = &events_;
    plugin_descriptor.on_action = [bus, id](const std::string& action, const Json& payload) {
        bus->publish(UiPluginActionEvent{id, action, payload});
    };
    const auto activation = manifest.value("activation_action", std::string{});
    if (!activation.empty())
        plugin_descriptor.on_activate = [bus, id, activation] {
            bus->publish(UiPluginActionEvent{id, activation, Json::object()});
        };
    check_descriptor(plugin_descriptor);

    return plugin_descriptor;
}
bool UiShellCore::Impl::load(const Json& manifest,
                             const std::string& file,
                             bool scanned,
                             std::vector<std::shared_ptr<Entry>>* retired) {
    try {
        if (!manifest.is_object())
            return false;
        const auto manifest_bytes = json_memory_cost(manifest, kMaxUiDocumentBytes);
        if (file.size() > 4096)
            return false;
        // 先预约再复制，退役及执行中的旧条目由票据继续计入峰值。
        std::unique_lock state_lock(state_->mutex_);
        running();
        const auto id = manifest.at("plugin_id").get<std::string>();
        const auto existing = state_->plugins_.find(id);
        if (existing != state_->plugins_.end() && existing->second->declarative_ &&
            existing->second->manifest_ == manifest && existing->second->file_ == file &&
            existing->second->scanned_ == scanned)
            return true;
        if (state_->plugins_.size() >= kMaxUiPlugins && existing == state_->plugins_.end())
            return false;
        auto ticket = plugin_budget_.reserve(3 * manifest_bytes + file.size() + 4096);
        auto plugin_descriptor = declarative_descriptor(manifest);
        auto entry = std::make_shared<Entry>();
        entry->identity_ = identity_;
        entry->budget_ticket_ = std::move(ticket);
        entry->descriptor_ = std::move(plugin_descriptor);
        entry->manifest_ = manifest;
        entry->file_ = file;
        entry->declarative_ = true;
        entry->scanned_ = scanned;
        std::shared_ptr<Entry> previous;
        {
            running();
            auto iterator = state_->plugins_.find(id);
            if (iterator != state_->plugins_.end()) {
                if (!iterator->second->declarative_)
                    throw std::invalid_argument("native UI plugin ID already registered");
                if (iterator->second->manifest_ == manifest && iterator->second->file_ == file &&
                    iterator->second->scanned_ == scanned)
                    return true;
                previous = iterator->second;
                previous->active_ = false;
            }
            entry->scope_ = id + "/" + std::to_string(++state_->serial_);
            state_->plugins_.insert_or_assign(id, entry);
        }
        state_lock.unlock();
        if (previous) {
            if (retired)
                retired->push_back(previous);
            else
                retire(previous);
        }
        return true;
    } catch (const std::exception& error) {
        log(LogLevel::Warning, "ui_shell", error.what());
        return false;
    }
}
void UiShellCore::dispatch_plugin_action(const std::string& plugin_id, const std::string& action, const Json& payload) {
    if (action.empty() || action.size() > 192 || !payload.is_object())
        throw std::invalid_argument("invalid plugin action");
    (void)json_memory_cost(payload, kMaxUiDocumentBytes);
    std::shared_ptr<Entry> entry;
    {
        std::lock_guard lock(impl_->state_->mutex_);
        impl_->running();
        entry = impl_->require(plugin_id);
        if (!entry->declarative_ || !view(entry, impl_->layout_.snapshot(), impl_->services_).effective())
            throw std::invalid_argument("declarative plugin unavailable");
    }
    invoke(entry, [&](const auto& descriptor) {
        descriptor.on_action(action, payload);
    });
}
void UiShellCore::shutdown() {
    auto& implementation = *impl_;
    std::map<std::string, std::shared_ptr<Entry>> removed;
    {
        std::lock_guard lock(implementation.state_->mutex_);
        if (!implementation.state_->running_)
            return;
        implementation.state_->running_ = false;
        removed.swap(implementation.state_->plugins_);
        for (const auto& [id, entry] : removed) {
            (void)id;
            entry->active_ = false;
        }
        implementation.state_->drawer_.clear();
        implementation.state_->overlays_.clear();
        implementation.state_->activations_.clear();
    }
    for (const auto& [id, entry] : removed) {
        (void)id;
        retire(entry);
    }
    implementation.subscriptions_.clear();
    implementation.events_.publish(StageBoundsEvent{}); // 回调以弱引用捕获 Shared，绝不捕获 this
}
void UiShellCore::register_plugin(UiPluginDescriptor plugin_descriptor) {
    check_descriptor(plugin_descriptor);
    auto& implementation = *impl_;
    auto entry = std::make_shared<Entry>();
    entry->identity_ = current_resource_identity();
    entry->descriptor_ = std::move(plugin_descriptor);
    if (entry->identity_.owner.empty())
        throw std::invalid_argument("UI plugin registration requires an owner ResourceScope");
    std::lock_guard lock(implementation.state_->mutex_);
    implementation.running();
    const auto& id = entry->descriptor_.plugin_id;
    if (implementation.state_->plugins_.contains(id))
        throw std::invalid_argument("UI plugin already registered: " + id);
    if (implementation.state_->plugins_.size() >= kMaxUiPlugins)
        throw std::length_error("UI plugin count budget exceeded");
    entry->scope_ = id + "/" + std::to_string(++implementation.state_->serial_);
    implementation.state_->plugins_.emplace(id, entry);
}
void UiShellCore::unregister_plugin(const std::string& id) {
    auto& implementation = *impl_;
    std::shared_ptr<Entry> removed;
    {
        std::lock_guard lock(implementation.state_->mutex_);
        auto iterator = implementation.state_->plugins_.find(id);
        if (iterator == implementation.state_->plugins_.end())
            return;
        removed = iterator->second;
        removed->active_ = false;
        implementation.state_->plugins_.erase(iterator);
        if (implementation.state_->drawer_ == id)
            implementation.state_->drawer_.clear();
        implementation.state_->overlays_.erase(id);
    }
    retire(removed);
}
bool UiShellCore::load_declarative_plugin_file(const std::string& path) {
    try {
        std::vector<std::shared_ptr<Entry>> retired;
        bool loaded;
        {
            std::lock_guard scan_lock(impl_->scan_mutex_);
            loaded = impl_->load(read_ui_json(path), path, false, &retired);
        }
        for (const auto& entry : retired)
            retire(entry);
        return loaded;
    } catch (const std::exception& error) {
        log(LogLevel::Warning, "ui_shell", error.what());
        return false;
    }
}
bool UiShellCore::load_declarative_plugin_json(const Json& manifest) {
    std::vector<std::shared_ptr<Entry>> retired;
    bool loaded;
    {
        std::lock_guard scan_lock(impl_->scan_mutex_);
        loaded = impl_->load(manifest, {}, false, &retired);
    }
    for (const auto& entry : retired)
        retire(entry);
    return loaded;
}
void UiShellCore::set_plugin_visible(const std::string& id, bool visible) {
    auto& implementation = *impl_;
    std::lock_guard lock(implementation.state_->mutex_);
    implementation.running();
    auto entry = implementation.require(id);
    if (!visible && !entry->descriptor_.allow_hide)
        throw std::invalid_argument("UI plugin cannot be hidden: " + id);
    implementation.layout_.set_plugin(id, {{"visible", visible}});
    if (!visible) {
        if (implementation.state_->drawer_ == id)
            implementation.state_->drawer_.clear();
        implementation.state_->overlays_.erase(id);
    }
}
bool UiShellCore::is_plugin_visible(const std::string& id) const {
    const auto& implementation = *impl_;
    std::lock_guard lock(implementation.state_->mutex_);
    auto iterator = implementation.state_->plugins_.find(id);
    return iterator != implementation.state_->plugins_.end() &&
           requested_visibility(implementation.layout_.snapshot(), iterator->second->descriptor_);
}
void UiShellCore::set_plugin_order(const std::string& id, int order) {
    auto& implementation = *impl_;
    std::lock_guard lock(implementation.state_->mutex_);
    implementation.running();
    (void)implementation.require(id);
    implementation.layout_.set_plugin(id, {{"order", order}});
}
void UiShellCore::set_plugin_slot(const std::string& id, UiSlot slot) {
    (void)ui_slot_name(slot);
    auto& implementation = *impl_;
    std::lock_guard lock(implementation.state_->mutex_);
    implementation.running();
    (void)implementation.require(id);
    implementation.layout_.set_plugin(id, {{"slot", slot}});
    if (slot != UiSlot::DockDrawer && implementation.state_->drawer_ == id)
        implementation.state_->drawer_.clear();
    if (slot != UiSlot::DockOverlay)
        implementation.state_->overlays_.erase(id);
}
Json UiShellCore::list_plugins() const {
    const auto& implementation = *impl_;
    std::lock_guard lock(implementation.state_->mutex_);
    Json result = Json::array();
    for (const auto& plugin : implementation.views(implementation.layout_.snapshot())) {
        const auto& plugin_descriptor = plugin.entry->descriptor_;
        result.push_back({{"plugin_id", plugin_descriptor.plugin_id},
                          {"title", plugin_descriptor.title},
                          {"slot", plugin.slot},
                          {"order", plugin.order},
                          {"source", plugin_descriptor.source},
                          {"allow_hide", plugin_descriptor.allow_hide},
                          {"ui_visible", plugin.visible},
                          {"backend_ready", plugin.ready},
                          {"effectively_visible", plugin.effective()}});
    }
    return result;
}
std::size_t UiShellCore::scan_declarative_plugins() {
    auto& implementation = *impl_;
    std::unique_lock scan_lock(implementation.scan_mutex_);
    // Keep the initially resolved source: resolving again while it is missing would
    // silently switch to a fallback and bypass the last-good-snapshot check below.
    std::vector<std::filesystem::path> roots{implementation.plugin_config_root_};
    if (!implementation.paths_.data_dir.empty())
        roots.push_back(std::filesystem::path(implementation.paths_.data_dir) / "ui_plugins");
    std::map<std::string, std::pair<Json, std::string>> manifests;
    std::set<std::string> invalid_files;
    std::size_t file_count = 0, file_bytes = 0, manifest_bytes = 0;
    for (const auto& root : roots) {
        std::error_code error_code;
        if (!std::filesystem::exists(root, error_code)) {
            if (error_code)
                return 0;
            std::lock_guard state_lock(implementation.state_->mutex_);
            for (const auto& [id, entry] : implementation.state_->plugins_) {
                (void)id;
                if (entry->scanned_ && std::filesystem::path(entry->file_).parent_path() == root)
                    return 0; // 已有来源突然消失，保留最后有效快照。
            }
            continue;
        }
        std::vector<std::filesystem::path> files;
        std::filesystem::directory_iterator iterator(root, error_code), end;
        if (error_code)
            return 0;
        for (; iterator != end; iterator.increment(error_code)) {
            if (error_code)
                return 0;
            const bool regular_file = iterator->is_regular_file(error_code);
            if (error_code)
                return 0;
            if (regular_file && iterator->path().extension() == ".json") {
                const auto size = iterator->file_size(error_code);
                if (error_code || ++file_count > kMaxUiPlugins || size > kMaxUiPluginBytes - file_bytes ||
                    iterator->path().string().size() > 4096)
                    return 0; // 不完整扫描不得撤销已有插件，也不生成无界文件列表。
                file_bytes += static_cast<std::size_t>(size);
                files.push_back(iterator->path());
            }
        }
        if (error_code)
            return 0;
        std::sort(files.begin(), files.end());
        for (const auto& path : files) {
            try {
                auto manifest = read_ui_json(path);
                const auto cost = json_memory_cost(manifest, kMaxUiDocumentBytes);
                if (cost > kMaxUiPluginBytes - manifest_bytes)
                    return 0;
                manifest_bytes += cost;
                const auto id = manifest.at("plugin_id").get<std::string>();
                if (!manifest.contains("schema") || !UiSchemaRenderer::validate(manifest["schema"]))
                    throw std::invalid_argument("invalid plugin schema");
                manifests.insert_or_assign(id, std::make_pair(std::move(manifest), path.string()));
            } catch (const std::exception&) {
                invalid_files.insert(path.string());
            }
        }
    }
    std::vector<std::shared_ptr<Entry>> removed;
    std::size_t loaded = 0;
    for (const auto& [id, source] : manifests) {
        (void)id;
        if (implementation.load(source.first, source.second, true, &removed))
            ++loaded;
    }
    {
        std::lock_guard lock(implementation.state_->mutex_);
        for (auto iterator = implementation.state_->plugins_.begin();
             iterator != implementation.state_->plugins_.end();) {
            const auto& entry = iterator->second;
            if (entry->scanned_ && !manifests.contains(iterator->first) && !invalid_files.contains(entry->file_)) {
                if (implementation.state_->drawer_ == iterator->first)
                    implementation.state_->drawer_.clear();
                entry->active_ = false;
                implementation.state_->overlays_.erase(iterator->first);
                removed.push_back(entry);
                iterator = implementation.state_->plugins_.erase(iterator);
            } else
                ++iterator;
        }
    }
    scan_lock.unlock();
    for (const auto& entry : removed)
        retire(entry);
    return loaded;
}
} // namespace agentluo::ui_shell
