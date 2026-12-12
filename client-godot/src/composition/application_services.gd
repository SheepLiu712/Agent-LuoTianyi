extends RefCounted
## 唯一的服务装配根：显式构造并接线服务，同时协调媒体根目录切换、回滚和缓存重绑。

# 平台端口与实现。
const AudioDeviceService = preload("res://src/platform/audio_device_service.gd")
const DecoderFactory = preload("res://src/media/decoder_factory.gd")
const ExternalLinkOpener = preload("res://src/platform/external_link_opener.gd")
const GodotAudioDeviceService = preload("res://src/platform/godot_audio_device_service.gd")
const GodotExternalLinkOpener = preload("res://src/platform/godot_external_link_opener.gd")
const GodotSystemTrayService = preload("res://src/platform/godot_system_tray_service.gd")
const PasswordEncryption = preload("res://src/platform/password_encryption.gd")
const RuntimeEnvironment = preload("res://src/platform/runtime_environment.gd")
const SecretProtection = preload("res://src/platform/secret_protection.gd")
const SystemTrayService = preload("res://src/platform/system_tray_service.gd")

# 网络与共享策略。
const AccountApi = preload("res://src/network/account_api.gd")
const AccountScope = preload("res://src/domain/account_scope.gd")
const AgreementApi = preload("res://src/network/agreement_api.gd")
const AvatarApi = preload("res://src/network/avatar_api.gd")
const DataTransferApi = preload("res://src/network/data_transfer_api.gd")
const Defaults = preload("res://src/network/network_defaults.gd")
const DynamicsApi = preload("res://src/network/dynamics_api.gd")
const HistoryApi = preload("res://src/network/history_api.gd")
const JsonRequest = preload("res://src/network/json_request.gd")
const LegacyImageApi = preload("res://src/network/legacy_image_api.gd")
const WebSocketTransport = preload("res://src/network/websocket_transport.gd")

# 存储端口、实现与迁移。
const AccountStore = preload("res://src/storage/account_store.gd")
const AudioCache = preload("res://src/storage/audio_cache.gd")
const AvatarStore = preload("res://src/storage/avatar_store.gd")
const CachePolicy = preload("res://src/storage/cache_policy.gd")
const DraftStore = preload("res://src/storage/draft_store.gd")
const GodotSettingsStore = preload("res://src/storage/godot_settings_store.gd")
const HistoryImageCache = preload("res://src/storage/history_image_cache.gd")
const LocalAccountStore = preload("res://src/storage/local_account_store.gd")
const LocalAssetStore = preload("res://src/storage/local_asset_store.gd")
const LocalCacheDatabase = preload("res://src/storage/local_cache_database.gd")
const LoginTokenStore = preload("res://src/storage/login_token_store.gd")
const MediaDirectoryMigrator = preload("res://src/storage/media_directory_migrator.gd")
const MigrationPort = preload("res://src/storage/python_media_migration_port.gd")
const ModelConfigStore = preload("res://src/storage/model_config_store.gd")
const PythonMediaMigration = preload("res://src/storage/python_media_migration.gd")
const ReadingPositionStore = preload("res://src/storage/reading_position_store.gd")
const ScopeSession = preload("res://src/storage/scope_session.gd")
const SettingsStore = preload("res://src/storage/settings_store.gd")
const SQLiteWorker = preload("res://src/storage/sqlite_worker.gd")
const WindowGeometryStore = preload("res://src/storage/window_geometry_store.gd")

# 会话与窗口。
const AccountSession = preload("res://src/session/account_session.gd")
const AppearanceTheme = preload("res://src/ui/appearance_theme.gd")
const AvatarSync = preload("res://src/session/avatar_sync.gd")
const CacheSettingsController = preload("res://src/session/cache_settings_controller.gd")
const ChatSession = preload("res://src/session/chat_session.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const ClientPreferences = preload("res://src/application/client_preferences.gd")
const DataTransferController = preload("res://src/session/data_transfer_controller.gd")
const DynamicsController = preload("res://src/session/dynamics_controller.gd")
const DynamicsPersistence = preload("res://src/session/dynamics_persistence.gd")
const DynamicsWindow = preload("res://src/ui/dynamics_window.gd")
const HistoryFetcher = preload("res://src/session/history_fetcher.gd")
const HistoryPolicy = preload("res://src/session/history_sync_policy.gd")
const HistorySync = preload("res://src/session/history_sync.gd")
const MessagePersistence = preload("res://src/session/message_persistence.gd")
const ModelExecutor = preload("res://src/session/model_executor.gd")
const ModelSettingsController = preload("res://src/session/model_settings_controller.gd")
const PreferencesController = preload("res://src/session/preferences_controller.gd")
const ReplyAudio = preload("res://src/media/reply_audio.gd")
const SettingsWindow = preload("res://src/ui/settings_window.gd")
const UiStyleController = preload("res://src/application/ui_style_controller.gd")
const DYNAMICS_WINDOW_SCENE = preload("res://scenes/ui/windows/dynamics_window.tscn")
const SETTINGS_WINDOW_SCENE = preload("res://scenes/ui/windows/settings_window.tscn")

const DEFAULT_RETENTION_DAYS := 90
const ACCOUNT_PROFILE_FILE := "account.cfg"
const CODE_MIGRATION_BUSY := "MIGRATION_BUSY"
const CODE_MEDIA_BUSY := "MEDIA_BUSY"
const CODE_SETTINGS_SAVE_FAILED := "SETTINGS_SAVE_FAILED"

var account: AccountSession
var chat: ChatSession
var models: ModelSettingsController
var dynamics: DynamicsController
var executor: ModelExecutor
var data_transfer: DataTransferController
var storage_worker: SQLiteWorker
var persistence: MessagePersistence
var scope_session: ScopeSession
var dynamics_persistence: DynamicsPersistence
var media_migration: MigrationPort
var avatar: AvatarSync
var cache: AudioCache
var images: HistoryImageCache
var client_preferences: ClientPreferences
var local_assets: LocalAssetStore
var audio_devices: AudioDeviceService
var media_migrator: MediaDirectoryMigrator
var system_tray: SystemTrayService
var storage: AccountStore
var log: ClientLog
var drafts: DraftStore
var settings: SettingsStore
var dynamics_settings: SettingsStore
var ui_style: UiStyleController
var custom_palettes_path: String = ""

var _runtime: RuntimeEnvironment
var _data_root := ""
var _media_root := ""
var _host_callbacks: Dictionary = {}
var _retention_days := DEFAULT_RETENTION_DAYS
var _is_migrating := false


func _init(layout_path: String, runtime: RuntimeEnvironment, log_directory: String) -> void:
	_runtime = runtime
	settings = GodotSettingsStore.new(layout_path)
	dynamics_settings = GodotSettingsStore.new(layout_path.get_base_dir().path_join("dynamics-window.cfg"))
	log = ClientLog.new(log_directory, ClientLog.DEFAULT_MAX_BYTES, runtime)
	custom_palettes_path = layout_path.get_base_dir().path_join("custom_palettes.json")
	# 每次启动先清理共享注册表，避免其他数据目录的自定义色板残留。
	AppearanceTheme.registry().clear_custom()
	AppearanceTheme.load_custom_palettes(custom_palettes_path)
	client_preferences = ClientPreferences.new()
	client_preferences.set_logger(log)
	client_preferences.configure(settings)
	ui_style = UiStyleController.new()
	ui_style.set_logger(log)
	ui_style.configure(client_preferences)
	ui_style.set_preferences(client_preferences)
	client_preferences.values_changed.connect(_on_preferences_changed)
	_on_preferences_changed(
		[
			"debug_log_enabled",
			"network_timeout_profile",
			"history_page_size",
			"dynamics_retention_days",
		]
	)


static func create_window_geometry_store(layout_path: String) -> WindowGeometryStore:
	return WindowGeometryStore.new(layout_path.get_base_dir().path_join("window-geometry.cfg"))


static func create_external_link_opener() -> ExternalLinkOpener:
	return GodotExternalLinkOpener.new()


func mount_services(
	host: Node,
	injected_account: AccountSession,
	layout_path: String,
	encryption: PasswordEncryption,
	secrets: SecretProtection,
	decoder_factory: DecoderFactory
) -> void:
	_data_root = layout_path.get_base_dir()
	_mount_personalization()
	_mount_account(host, injected_account, encryption, secrets)
	_mount_models(host, secrets)
	_mount_media(host)
	_mount_persistence(host)
	_mount_dynamics(host)
	_create_chat(decoder_factory)
	_mount_data_transfer(host)
	media_migration.items_imported.connect(_on_media_items_imported)
	host.add_child(chat)
	_mount_avatar(host, secrets)


func create_settings_window() -> Dictionary:
	var controller := PreferencesController.new(
		JsonRequest.new(Defaults.DEFAULT_HTTP_TIMEOUT_SECONDS, Defaults.DEFAULT_MAX_BODY_BYTES, log), log
	)
	var window := SETTINGS_WINDOW_SCENE.instantiate() as SettingsWindow
	var session: Dictionary = account.get_session()
	var scope := AccountScope.cache_key(session)
	window.set_cache_controller(_create_cache_controller())
	window.set_ui_style(ui_style)
	window.set_logger(log)
	if _runtime != null:
		window.set_release_info(_runtime.get_release_info())
	window.setup(
		controller, models, executor, chat.clear_cache, storage, cache.get_directory(), _data_root, settings, scope
	)
	window.set_data_transfer(data_transfer, func() -> Dictionary: return account.get_session())
	window.reconnect_requested.connect(func() -> void: reconnect_chat())
	window.set_media_migration(media_migration)
	window.set_avatar_source(avatar)
	window.set_personalization_context(_personalization_context())
	var agreements := AgreementApi.new(Defaults.DEFAULT_HTTP_TIMEOUT_SECONDS, log)
	window.add_child(agreements)
	window.set_agreement_loader(
		func() -> Dictionary: return await agreements.fetch_document_async(str(account.get_session().get("server", "")))
	)
	# 窗口展示后即发即忘；控制器以 generation 丢弃关闭窗口后的响应。
	return {"window": window, "start": func() -> void: controller.start_async(account.get_session())}


func create_dynamics_window() -> Dictionary:
	var window := DYNAMICS_WINDOW_SCENE.instantiate() as DynamicsWindow
	window.set_ui_style(ui_style)
	window.set_logger(log)
	var session: Dictionary = account.get_session()
	var scope := AccountScope.cache_key(session)
	window.setup(dynamics, dynamics_settings, drafts, scope)
	window.set_avatar_source(avatar)
	return {"window": window, "start": Callable()}


## 导入完成或恢复失败后，重建聊天连接并让历史从库与服务端重新取 state/epoch。
func reconnect_chat() -> bool:
	if chat == null or account == null:
		return false
	var session: Dictionary = account.get_session()
	if str(session.get("message_token", "")).is_empty():
		return false
	chat.stop()
	return chat.start(session) == OK


func _enforce_media_limit() -> void:
	if cache == null or images == null:
		return
	var audio := cache.get_directory()
	var pictures := images.get_directory()
	if audio.is_empty() or pictures.is_empty() or audio.get_file() != pictures.get_file():
		return
	var mib := CacheSettingsController.capacity_for(settings, audio.get_file())
	var result := CachePolicy.enforce_limit(audio, pictures, CachePolicy.compute_capacity_bytes(mib))
	if not result.ok:
		push_error("媒体缓存淘汰失败，未清理 %d 个文件。" % result.skipped_count)


func get_media_root() -> String:
	return _media_root


func apply_media_root(target_dir: String) -> Dictionary:
	if _is_migrating or media_migrator == null:
		return {"ok": false, "code": CODE_MIGRATION_BUSY}
	if _media_busy():
		return {"ok": false, "code": CODE_MEDIA_BUSY}
	var is_default_target := target_dir.strip_edges().is_empty()
	var target := _data_root if is_default_target else target_dir
	var validated := _validate_media_target(target)
	if not bool(validated.get("ok", false)):
		return validated
	_is_migrating = true
	var result := _migrate_media(str(validated.get("normalized_path", "")), is_default_target)
	_is_migrating = false
	return result


func set_host_callbacks(callbacks: Dictionary) -> void:
	_host_callbacks = callbacks.duplicate()


func _mount_personalization() -> void:
	local_assets = LocalAssetStore.new(_data_root)
	audio_devices = GodotAudioDeviceService.new()
	media_migrator = MediaDirectoryMigrator.new()
	system_tray = GodotSystemTrayService.new()
	_media_root = _data_root
	var saved := str(client_preferences.get_value("media_root"))
	if saved.is_empty():
		return
	var validated := _validate_media_target(saved)
	if bool(validated.get("ok", false)):
		_media_root = str(validated.get("normalized_path", ""))


func _mount_account(
	host: Node, injected_account: AccountSession, encryption: PasswordEncryption, secrets: SecretProtection
) -> void:
	drafts = DraftStore.new(_data_root.path_join("drafts"), log)
	var credentials := LoginTokenStore.new(secrets, _data_root.path_join("accounts"), log)
	storage = LocalAccountStore.new(_data_root.path_join(ACCOUNT_PROFILE_FILE), credentials)
	account = injected_account
	if account == null:
		account = AccountSession.new(
			AccountApi.new(encryption, Defaults.DEFAULT_HTTP_TIMEOUT_SECONDS, log), storage, log
		)
	host.add_child(account)


func _mount_models(host: Node, secrets: SecretProtection) -> void:
	models = ModelSettingsController.new(
		JsonRequest.new(Defaults.DEFAULT_HTTP_TIMEOUT_SECONDS, Defaults.DEFAULT_MAX_BODY_BYTES, log),
		ModelConfigStore.new(secrets, _data_root.path_join("models"), log),
		log
	)
	host.add_child(models)


func _mount_media(host: Node) -> void:
	cache = AudioCache.new(_media_root.path_join("audio"), log)
	images = HistoryImageCache.new(
		_media_root.path_join("images"),
		log,
		func() -> LegacyImageApi: return LegacyImageApi.new(log, Defaults.IMAGE_TIMEOUT_SECONDS)
	)
	cache.capacity_changed.connect(_enforce_media_limit)
	images.capacity_changed.connect(_enforce_media_limit)
	# 目录随登录切换而变；Python 来源只由用户显式选择。
	media_migration = PythonMediaMigration.new()
	media_migration.bind(
		func() -> String: return cache.get_directory(), func() -> String: return images.get_directory()
	)
	media_migration.set_scope_provider(_migration_session)
	media_migration.set_logger(log)
	host.add_child(media_migration)


func _migration_session() -> Dictionary:
	var session := account.get_session()
	session["history_root"] = _data_root.path_join("history")
	session["history_epoch"] = chat.get_history_state().get("history_epoch", "")
	return session


func _mount_persistence(host: Node) -> void:
	# 连接只属于工作线程：装配层造线程与门面，会话层只拿门面。
	storage_worker = SQLiteWorker.new(func() -> LocalCacheDatabase: return LocalCacheDatabase.new(), log)
	host.add_child(storage_worker)
	storage_worker.start()
	# 聊天与动态共用同一条连接：ScopeSession 负责幂等打开账号作用域。
	scope_session = ScopeSession.new(storage_worker)
	persistence = MessagePersistence.new(scope_session)
	dynamics_persistence = DynamicsPersistence.new(scope_session)


func _mount_dynamics(host: Node) -> void:
	var dynamics_api := DynamicsApi.new(log, Defaults.DEFAULT_HTTP_TIMEOUT_SECONDS)
	dynamics = DynamicsController.new(log, dynamics_persistence, Defaults.DEFAULT_HTTP_TIMEOUT_SECONDS, dynamics_api)
	dynamics.set_retention_days(_retention_days)
	dynamics.set_history_root(_data_root.path_join("history"))
	host.add_child(dynamics)


func _create_chat(decoder_factory: DecoderFactory) -> void:
	var history := HistorySync.new(
		HistoryFetcher.new(HistoryApi.new(Defaults.DEFAULT_HTTP_TIMEOUT_SECONDS, log)), persistence, log
	)
	var reading := ReadingPositionStore.new(_data_root.path_join("reading"))
	executor = ModelExecutor.new(models, log, Defaults.MODEL_TIMEOUT_SECONDS)
	var audio := ReplyAudio.new(log, Callable(), cache, decoder_factory)
	chat = ChatSession.new(
		WebSocketTransport.new(Callable(), log), log, audio, history, reading, images, executor, persistence
	)
	_on_preferences_changed(["voice_auto_play", "voice_speed", "audio_output_device"])
	chat.set_history_root(_data_root.path_join("history"))
	chat.set_media_migration(media_migration)
	history.history_epoch_changed.connect(_on_import_history_changed)


func _on_import_history_changed(_epoch: String, _character: String) -> void:
	if media_migration.is_busy():
		media_migration.stop()


func _mount_data_transfer(host: Node) -> void:
	data_transfer = DataTransferController.new(
		log, DataTransferApi.new(log, Defaults.TRANSFER_TIMEOUT_SECONDS, Defaults.TRANSFER_MEMORY_LIMIT_BYTES)
	)
	data_transfer.export_finished.connect(chat.reconnect_after_export)
	host.add_child(data_transfer)
	data_transfer.start(account.get_session())


func _mount_avatar(host: Node, secrets: SecretProtection) -> void:
	# 头像存储与同步 API 都从装配根注入：会话层不负责选实现。
	var avatar_api := AvatarApi.new(Defaults.DEFAULT_HTTP_TIMEOUT_SECONDS, log)
	host.add_child(avatar_api)
	var root := _data_root.path_join("avatar")
	var tokens := LoginTokenStore.new(secrets, root.path_join("credentials"), log)
	avatar = AvatarSync.new(AvatarStore.new(root, log, tokens), log, avatar_api)
	host.add_child(avatar)
	chat.set_avatar(avatar)


func _on_media_items_imported(kind: String, ids: Array[String]) -> void:
	_enforce_media_limit()
	if kind == MigrationPort.KIND_AUDIO:
		chat.refresh_message_audio(ids)
	else:
		chat.refresh_message_images(ids)


func _validate_media_target(target: String) -> Dictionary:
	var validated: Dictionary = media_migrator.ensure_target_writable(target, _data_root)
	if not bool(validated.get("ok", false)):
		return validated
	var paths: Dictionary[String, String] = {
		"audio": cache.get_directory() if cache != null else "",
		"images": images.get_directory() if images != null else "",
	}
	for kind: String in paths:
		var child := str(validated.get("normalized_path", "")).path_join(kind)
		var scope := paths[kind].get_file()
		if not scope.is_empty():
			child = child.path_join(scope)
		var checked: Dictionary = media_migrator.ensure_target_writable(child, _data_root)
		if not bool(checked.get("ok", false)):
			return checked
	return validated


func _on_preferences_changed(keys: Array[String]) -> void:
	var setters := _preference_setters()
	for key: String in keys:
		var setter: Callable = setters.get(key, Callable())
		if setter.is_valid():
			setter.call(client_preferences.get_value(key))


func _preference_setters() -> Dictionary[String, Callable]:
	return {
		"debug_log_enabled": _set_debug_logging,
		"network_timeout_profile": _set_network_timeout_profile,
		"history_page_size": _set_history_page_size,
		"dynamics_retention_days": _set_retention_days,
		"voice_auto_play": _set_voice_auto_play,
		"voice_speed": _set_voice_speed,
		"audio_output_device": _set_audio_device,
		"media_root": _on_media_root_changed,
	}


func _set_network_timeout_profile(value: Variant) -> void:
	Defaults.set_timeout_profile(str(value))


func _set_history_page_size(value: Variant) -> void:
	HistoryPolicy.set_page_size(int(value))


func _set_voice_auto_play(value: Variant) -> void:
	if chat != null:
		chat.set_auto_play(bool(value))


func _set_voice_speed(value: Variant) -> void:
	if chat != null:
		chat.set_playback_speed(float(value))


func _set_debug_logging(enabled: Variant) -> void:
	log.set_debug_enabled(bool(enabled))


func _set_retention_days(days: Variant) -> void:
	_retention_days = int(days)
	if dynamics != null:
		dynamics.set_retention_days(_retention_days)


func _set_audio_device(device: Variant) -> void:
	if audio_devices == null:
		return
	if not audio_devices.set_output_device(str(device)):
		audio_devices.set_output_device(AudioDeviceService.DEFAULT_OUTPUT_DEVICE)


func _media_busy() -> bool:
	if cache != null and cache.is_busy():
		return true
	if images != null and images.is_busy():
		return true
	return media_migration != null and media_migration.is_busy()


func _migrate_media(target: String, is_default_target: bool) -> Dictionary:
	var previous := _media_root
	var result: Dictionary = media_migrator.migrate(previous, target)
	if not bool(result.get("ok", false)):
		return result
	var saved: Error = client_preferences.save_values({"media_root": "" if is_default_target else target})
	if saved != OK:
		var rollback: Dictionary = media_migrator.migrate(target, previous)
		if not bool(rollback.get("ok", false)):
			_rebind_media(target)
		return {"ok": false, "code": CODE_SETTINGS_SAVE_FAILED, "rollback_ok": bool(rollback.get("ok", false))}
	_rebind_media(target)
	return result


func _rebind_media(target: String) -> void:
	_media_root = target
	cache.set_root(target.path_join("audio"))
	images.set_root(target.path_join("images"))
	var ids: Array[String] = []
	for message: Dictionary in chat.get_messages():
		ids.append(str(message.get("id", "")))
	chat.refresh_message_audio(ids)
	chat.refresh_message_images(ids)


func _on_media_root_changed(value: Variant) -> void:
	if _is_migrating or media_migrator == null:
		return
	var result := apply_media_root(str(value))
	if not bool(result.get("ok", false)):
		_is_migrating = true
		var restore_error: Error = client_preferences.save_values({"media_root": _media_root})
		_is_migrating = false
		if restore_error != OK:
			(
				log
				. record_as(
					"business",
					"settings_save_failed",
					{
						"code": CODE_SETTINGS_SAVE_FAILED,
						"phase": "failed",
						"level": "WARN",
						"detail": "Media root preference rollback failed: " + error_string(restore_error),
					}
				)
			)


func _personalization_context() -> Dictionary:
	var context: Dictionary = {
		"open_logs": Callable(),
		"reset_window_layout": Callable(),
		"get_avatar_framing": Callable(),
		"reset_avatar_framing": Callable(),
	}
	context.merge(_host_callbacks, true)
	(
		context
		. merge(
			{
				"preferences": client_preferences,
				"account_session": account,
				"chat_session": chat,
				"audio_devices": audio_devices,
				"local_assets": local_assets,
				"media_migrator": media_migrator,
				"apply_media_root": apply_media_root,
			},
			true
		)
	)
	return context


func _create_cache_controller() -> CacheSettingsController:
	var controller := CacheSettingsController.new(log.create_module_logger("settings"))
	controller.set_personalization(
		_enforce_media_limit,
		get_media_root,
		apply_media_root,
		_current_media_paths
	)
	return controller


func _current_media_paths() -> Dictionary:
	var session: Dictionary = account.get_session()
	return {
		"audio": cache.get_directory(), "images": images.get_directory(),
		"label": "%s @ %s" % [session.get("username", ""), session.get("server", "")],
	}
