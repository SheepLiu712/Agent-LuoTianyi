extends RefCounted
## 唯一的服务装配根：不做全局查找，也不承担业务状态迁移。
const Defaults = preload("res://src/network/network_defaults.gd")
const AccountScope = preload("res://src/domain/account_scope.gd")
const HistoryPolicy = preload("res://src/session/history_sync_policy.gd")
const CachePolicy = preload("res://src/storage/cache_pruner.gd")

var account: Node
var chat: Node
var models: Node
var dynamics: Node
var executor: Node
var data_transfer: Node
var storage_worker: Node
var persistence: RefCounted
var scope_session: RefCounted
var dynamics_persistence: RefCounted
var media_migration: Node
var avatar: Node
var cache: RefCounted
var images: Node
var client_preferences: RefCounted
var local_assets: Resource
var audio_devices: Resource
var media_migrator: Resource
var system_tray: Resource
var storage: RefCounted
var log: RefCounted
var drafts: RefCounted
var settings: Resource
var dynamics_settings: Resource
var ui_style: RefCounted
var _runtime: Resource
var _data_root := ""
var _media_root := ""
var _host_callbacks: Dictionary = {}
var _debug_forced := false
var _retention_days := 90
var _migrating := false

static func create_geometry(layout_path: String) -> Resource:
	return preload("res://src/storage/window_geometry.gd").new(layout_path.get_base_dir().path_join("window-geometry.cfg"))

func _init(layout_path: String, runtime: Resource) -> void:
	_runtime = runtime
	settings = preload("res://src/storage/godot_settings_store.gd").new(layout_path)
	dynamics_settings = preload("res://src/storage/godot_settings_store.gd").new(layout_path.get_base_dir().path_join("dynamics-window.cfg"))
	log = preload("res://src/logging/client_log.gd").new("user://logs" if layout_path == "user://window_layout.cfg" else layout_path.get_base_dir().path_join("logs"),8*1024*1024,runtime)
	client_preferences = preload("res://src/application/client_preferences.gd").new()
	client_preferences.set_logger(log)
	client_preferences.configure(settings)
	ui_style = preload("res://src/application/ui_style.gd").new()
	ui_style.set_logger(log)
	ui_style.configure(settings)
	ui_style.set_preferences(client_preferences)
	_debug_forced = runtime != null and "--debug-log" in runtime.arguments()
	client_preferences.changed.connect(_preferences_changed)
	_preferences_changed(["debug_log_enabled", "network_timeout_profile", "history_page_size", "dynamics_retention_days"])

func mount(host: Node, injected_account: Node, layout_path: String, encryption: Resource, secrets: Resource, decoder_factory: Resource) -> void:
	var data_root := layout_path.get_base_dir()
	_data_root = data_root
	_mount_personalization(data_root)
	drafts = preload("res://src/storage/draft_store.gd").new(data_root.path_join("drafts"),log)
	var credentials = preload("res://src/storage/credential_store.gd").new(secrets,data_root.path_join("accounts"),log)
	storage = preload("res://src/storage/godot_storage_service.gd").new(data_root.path_join("account.cfg"),credentials)
	account = injected_account
	if account == null:
		account = preload("res://src/session/account_session.gd").new(preload("res://src/network/account_api.gd").new(encryption,Defaults.DEFAULT_HTTP_TIMEOUT_SECONDS,log),storage,log)
	host.add_child(account)
	models = preload("res://src/session/model_settings.gd").new(preload("res://src/network/json_request.gd").new(Defaults.DEFAULT_HTTP_TIMEOUT_SECONDS,Defaults.DEFAULT_MAX_BODY_BYTES,log),preload("res://src/storage/model_store.gd").new(secrets,data_root.path_join("models"),log),log)
	host.add_child(models)
	cache = preload("res://src/storage/audio_cache.gd").new(_media_root.path_join("audio"),log)
	images = preload("res://src/storage/history_images.gd").new(_media_root.path_join("images"),log,
		func(): return preload("res://src/network/media_api.gd").new(log, Defaults.IMAGE_TIMEOUT_SECONDS))
	apply_cache_limit(int(client_preferences.get_value("cache_limit_mib")))
	# 目录随登录切换而变，所以用取数回调；Python 来源只由用户显式选择。
	media_migration = preload("res://src/storage/python_media_migration.gd").new()
	media_migration.bind(
		func() -> String: return cache.get_directory(),
		func() -> String: return images.get_directory())
	media_migration.set_settings(settings)
	media_migration.set_scope_provider(func(): return account.get_session())
	media_migration.set_logger(log)
	host.add_child(media_migration)
	images.set_local_source(func() -> String: return media_migration.get_images_directory())
	# 连接只属于工作线程：装配层造线程与门面，会话层只拿门面。
	storage_worker = preload("res://src/storage/sqlite_worker.gd").new(func() -> RefCounted: return preload("res://src/storage/sqlite_history_database.gd").new(),log)
	host.add_child(storage_worker)
	storage_worker.start()
	# 聊天与动态共用同一条连接：ScopeSession 负责幂等打开账号作用域。
	scope_session = preload("res://src/storage/scope_session.gd").new(storage_worker)
	persistence = preload("res://src/session/message_persistence.gd").new(scope_session)
	dynamics_persistence = preload("res://src/session/dynamics_persistence.gd").new(scope_session)
	var dynamics_api = preload("res://src/network/dynamics_api.gd").new(log, Defaults.DEFAULT_HTTP_TIMEOUT_SECONDS)
	dynamics = preload("res://src/session/dynamics_controller.gd").new(log, dynamics_persistence, Defaults.DEFAULT_HTTP_TIMEOUT_SECONDS, dynamics_api)
	dynamics.set_retention_days(_retention_days)
	dynamics.set_history_root(data_root.path_join("history"))
	host.add_child(dynamics)
	var history = preload("res://src/session/history_sync.gd").new(
		preload("res://src/network/history_api.gd").new(Defaults.DEFAULT_HTTP_TIMEOUT_SECONDS,log),persistence,log)
	var reading = preload("res://src/storage/reading_position.gd").new(data_root.path_join("reading"))
	executor = preload("res://src/session/model_executor.gd").new(models,log,Defaults.MODEL_TIMEOUT_SECONDS)
	var audio = preload("res://src/media/reply_audio.gd").new(log,Callable(),cache,decoder_factory)
	chat = preload("res://src/session/chat_session.gd").new(preload("res://src/network/websocket_transport.gd").new(Callable(),log),log,audio,history,reading,images,executor,persistence)
	_preferences_changed(["voice_auto_play", "voice_speed", "audio_output_device"])
	chat.set_history_root(data_root.path_join("history"))
	chat.set_media_migration(media_migration)
	data_transfer = preload("res://src/session/data_transfer_controller.gd").new(log,
		preload("res://src/network/data_transfer_api.gd").new(log, Defaults.TRANSFER_TIMEOUT_SECONDS, Defaults.TRANSFER_MEMORY_LIMIT_BYTES))
	host.add_child(data_transfer)
	if account.has_method("get_session"):
		data_transfer.start(account.get_session())
	media_migration.imported.connect(func(kind: String, ids: Array):
		if kind == "audio":
			chat.refresh_message_audio(ids)
		else:
			chat.refresh_message_images(ids))
	host.add_child(chat)
	# 头像存储与同步 API 都从装配根注入：会话层不负责选实现。
	var avatar_api = preload("res://src/network/avatar_api.gd").new(Defaults.DEFAULT_HTTP_TIMEOUT_SECONDS,log)
	host.add_child(avatar_api)
	avatar = preload("res://src/session/avatar_profile.gd").new(
		preload("res://src/storage/avatar_store.gd").new(data_root.path_join("avatar"),log),log,avatar_api)
	host.add_child(avatar)
	chat.set_avatar(avatar)

func create_settings() -> Dictionary:
	var controller = preload("res://src/session/preferences_controller.gd").new(preload("res://src/network/json_request.gd").new(Defaults.DEFAULT_HTTP_TIMEOUT_SECONDS,Defaults.DEFAULT_MAX_BODY_BYTES,log),log)
	var window = preload("res://scenes/ui/windows/settings_window.tscn").instantiate()
	var session: Dictionary = account.get_session()
	var scope := "%s\n%s" % [str(session.get("server", "")), str(session.get("username", ""))]
	window.set_cache_controller(_create_cache_controller())
	window.set_ui_style(ui_style)
	window.set_logger(log)
	if _runtime != null:
		window.set_release_info(_runtime.release_info())
	window.setup(controller,models,executor,chat.clear_cache,storage,cache.get_directory(),_data_root,settings,scope,data_transfer)
	window.set_data_transfer(data_transfer, func(): return account.get_session())
	window.reconnect_requested.connect(func(): reconnect_chat())
	window.set_media_migration(media_migration)
	window.set_avatar_source(avatar)
	window.set_personalization_context(_personalization_context())
	var agreements = preload("res://src/network/agreement_api.gd").new(Defaults.DEFAULT_HTTP_TIMEOUT_SECONDS, log)
	window.add_child(agreements)
	window.set_agreement_loader(func(): return await agreements.fetch_document(str(account.get_session().get("server", ""))))
	return {"window":window,"start":func(): controller.start(account.get_session())}

func create_dynamics() -> Dictionary:
	var window = preload("res://scenes/ui/windows/dynamics_window.tscn").instantiate()
	window.set_ui_style(ui_style)
	window.set_logger(log)
	var session: Dictionary = account.get_session()
	var scope := AccountScope.compute_key(str(session.get("server", "")), str(session.get("username", "")))
	window.setup(dynamics,dynamics_settings,drafts,scope)
	window.set_avatar_source(avatar)
	return {"window":window,"start":Callable()}


## 导入完成或恢复失败后，重建聊天连接并让历史从库与服务端重新取 state/epoch。
func reconnect_chat() -> bool:
	if chat == null or account == null:
		return false
	var session: Dictionary = account.get_session()
	if str(session.get("message_token", "")).is_empty():
		return false
	chat.stop()
	return chat.start(session) == OK

static func external_links() -> RefCounted:
	return preload("res://src/platform/godot_external_link_opener.gd").new()

func _mount_personalization(data_root: String) -> void:
	local_assets = preload("res://src/storage/local_asset_store.gd").new(data_root)
	audio_devices = preload("res://src/platform/godot_audio_device_service.gd").new()
	media_migrator = preload("res://src/storage/media_directory_migrator.gd").new()
	system_tray = preload("res://src/platform/godot_system_tray_service.gd").new()
	_media_root = data_root
	var saved := str(client_preferences.get_value("media_root"))
	if saved.is_empty():
		return
	var validated := _validate_media_target(saved)
	if validated.ok:
		_media_root = str(validated.normalized_path)

func _validate_media_target(target: String) -> Dictionary:
	var validated: Dictionary = media_migrator.validate_target(target, _data_root)
	if not validated.ok:
		return validated
	var paths := {"audio": cache.get_directory() if cache != null else "",
		"images": images.get_directory() if images != null else ""}
	for kind in paths:
		var child := str(validated.normalized_path).path_join(kind)
		var scope := str(paths[kind]).get_file()
		if not scope.is_empty():
			child = child.path_join(scope)
		var checked: Dictionary = media_migrator.validate_target(child, _data_root)
		if not checked.ok:
			return checked
	return validated

func _preferences_changed(keys: Array[String]) -> void:
	var setters := _preference_setters()
	for key in keys:
		var setter: Callable = setters.get(key, Callable())
		if setter.is_valid():
			setter.call(client_preferences.get_value(key))

func _preference_setters() -> Dictionary:
	return {
		"debug_log_enabled": _set_debug_logging,
		"network_timeout_profile": func(value): Defaults.set_timeout_profile(str(value)),
		"history_page_size": func(value): HistoryPolicy.set_page_size(int(value)),
		"dynamics_retention_days": _set_retention_days,
		"voice_auto_play": func(value):
			if chat != null: chat.set_auto_play(bool(value)),
		"voice_speed": func(value):
			if chat != null: chat.set_playback_speed(float(value)),
		"audio_output_device": _set_audio_device,
		"cache_limit_mib": func(value): apply_cache_limit(int(value)),
		"media_root": _media_root_changed,
	}

func _set_debug_logging(enabled: Variant) -> void:
	if not _debug_forced:
		log.set_debug_enabled(bool(enabled))

func _set_retention_days(days: Variant) -> void:
	_retention_days = int(days)
	if dynamics != null:
		dynamics.set_retention_days(_retention_days)

func _set_audio_device(device: Variant) -> void:
	if audio_devices == null:
		return
	if not audio_devices.set_output_device(str(device)):
		audio_devices.set_output_device("Default")

func apply_cache_limit(mib: int) -> void:
	var per_store := int(CachePolicy.capacity_bytes(CachePolicy.normalize_capacity_mib(mib)) / 2)
	if cache != null:
		cache.set_max_scope_bytes(per_store)
	if images != null:
		images.set_max_scope_bytes(per_store)

func get_media_root() -> String:
	return _media_root

func apply_media_root(target_dir: String) -> Dictionary:
	if _migrating or media_migrator == null:
		return {"ok": false, "code": "MIGRATION_BUSY"}
	if _media_busy():
		return {"ok": false, "code": "MEDIA_BUSY"}
	var target := _data_root if target_dir.strip_edges().is_empty() else target_dir
	var validated := _validate_media_target(target)
	if not validated.ok:
		return validated
	_migrating = true
	var result := _migrate_media(str(validated.normalized_path), target_dir.is_empty())
	_migrating = false
	return result

func _media_busy() -> bool:
	if cache != null and cache.is_busy():
		return true
	if images != null and images.is_busy():
		return true
	return media_migration != null and media_migration.is_busy()

func _migrate_media(target: String, use_default: bool) -> Dictionary:
	var previous := _media_root
	var result: Dictionary = media_migrator.migrate(previous, target)
	if not result.ok:
		return result
	var saved: Error = client_preferences.save_values({"media_root": "" if use_default else target})
	if saved != OK:
		var rollback: Dictionary = media_migrator.migrate(target, previous)
		if not rollback.ok:
			_rebind_media(target)
		return {"ok": false, "code": "SETTINGS_SAVE_FAILED", "rollback_ok": rollback.ok}
	_rebind_media(target)
	return result

func _rebind_media(target: String) -> void:
	_media_root = target
	cache.set_root(target.path_join("audio"))
	images.set_root(target.path_join("images"))
	var ids: Array = chat.get_messages().map(func(message): return str(message.id))
	chat.refresh_message_audio(ids)
	chat.refresh_message_images(ids)

func _media_root_changed(value: Variant) -> void:
	if _migrating or media_migrator == null:
		return
	var result := apply_media_root(str(value))
	if not result.ok:
		_migrating = true
		client_preferences.save_values({"media_root": _media_root})
		_migrating = false

func set_host_callbacks(callbacks: Dictionary) -> void:
	_host_callbacks = callbacks.duplicate()

func _personalization_context() -> Dictionary:
	var context := {"open_logs": Callable(), "reset_window_layout": Callable(),
		"get_avatar_framing": Callable(), "reset_avatar_framing": Callable()}
	context.merge(_host_callbacks, true)
	context.merge({"preferences": client_preferences, "account_session": account,
		"chat_session": chat, "audio_devices": audio_devices, "local_assets": local_assets,
		"media_migrator": media_migrator, "apply_cache_limit": apply_cache_limit,
		"apply_media_root": apply_media_root}, true)
	return context

func _create_cache_controller() -> RefCounted:
	var controller = preload("res://src/session/cache_settings_controller.gd").new()
	controller.set_personalization(client_preferences, apply_cache_limit, get_media_root,
		apply_media_root, func(): return {"audio": cache.get_directory(), "images": images.get_directory()})
	return controller
