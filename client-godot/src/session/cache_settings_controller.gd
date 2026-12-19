extends RefCounted
## 缓存统计、清理和旧端媒体迁移；不依赖场景或控件。
signal usage_invalidated
signal migration_progress_changed(state: Dictionary)

const SettingsStore = preload("res://src/storage/settings_store.gd")
const ModuleLogger = preload("res://src/logging/module_logger.gd")
const AccountStore = preload("res://src/storage/account_store.gd")
const MigrationPort = preload("res://src/storage/python_media_migration_port.gd")
const CachePolicy = preload("res://src/storage/cache_policy.gd")
const SETTINGS_SECTION := "media_capacity_mib"
const CODE_HISTORY_CLEAR_FAILED := "HISTORY_CLEAR_FAILED"
const CODE_MIGRATION_BUSY := "MIGRATION_BUSY"
const CODE_UNCONFIGURED := "UNCONFIGURED"

var _clear_cache: Callable
var _is_clearing := false
var _storage: AccountStore
var _directory := ""
var _app_directory := ""
var _migration: MigrationPort
var _last_imported := 0
var _settings_store: SettingsStore
var _scope := ""
var _capacity_mib := CachePolicy.DEFAULT_CAPACITY_MIB
var _pending_plan: Dictionary = {}
var _cache_stats: Dictionary = {}
var _log: ModuleLogger
var _capacity_changed: Callable
var _media_root_provider: Callable
var _media_root_migrator: Callable
var _media_paths: Callable


func _init(logger: ModuleLogger) -> void:
	_log = logger


func set_logger(logger: ModuleLogger) -> void:
	_log = logger


func set_personalization(
	capacity_changed: Callable,
	media_root_provider: Callable,
	media_root_migrator: Callable,
	media_paths: Callable
) -> void:
	_capacity_changed = capacity_changed
	_media_root_provider = media_root_provider
	_media_root_migrator = media_root_migrator
	_media_paths = media_paths


func save_capacity(mib: int) -> Error:
	if not _current_scope() or mib not in CachePolicy.CAPACITY_OPTIONS_MIB:
		return ERR_INVALID_PARAMETER
	var error := _persist_capacity(mib)
	if error != OK:
		return error
	_capacity_mib = mib
	if _capacity_changed.is_valid():
		_capacity_changed.call()
	invalidate_usage()
	return OK


func get_scope_label() -> String:
	if not _media_paths.is_valid():
		return _scope
	return str(_media_paths.call().get("label", _scope))


func get_media_root() -> String:
	return str(_media_root_provider.call()) if _media_root_provider.is_valid() else _app_directory


func can_migrate_media_root() -> bool:
	return _media_root_migrator.is_valid()


func migrate_media_root(target: String) -> Dictionary:
	if not _media_root_migrator.is_valid():
		return {"ok": false, "code": CODE_UNCONFIGURED}
	var result: Dictionary = _media_root_migrator.call(target)
	if result.get("ok", false):
		invalidate_usage()
	return result


func get_cache_stats() -> Dictionary:
	refresh_stats()
	var result := get_cache_stats_snapshot()
	result["total_bytes"] = int(result.get("media_bytes", 0))
	return result


## scope 是 AccountScope.cache_key() 生成的账号键；不接收原始身份拼接串。
func configure(
	clear_cache: Callable,
	storage_service: AccountStore,
	cache_directory: String,
	migration: MigrationPort,
	app_data_directory: String,
	settings_store: SettingsStore,
	scope: String
) -> void:
	_clear_cache = clear_cache
	_storage = storage_service
	_directory = cache_directory
	_app_directory = app_data_directory if not app_data_directory.is_empty() else cache_directory
	_settings_store = settings_store
	_scope = scope
	_cache_stats = {}
	_pending_plan = {}
	set_migration(migration)


func set_migration(migration: MigrationPort) -> void:
	if _migration != null and _migration.progress_changed.is_connected(_on_migration_progress):
		_migration.progress_changed.disconnect(_on_migration_progress)
	_migration = migration
	_last_imported = int(_migration.get_state().get("imported", 0)) if _migration != null else 0
	if _migration != null:
		_migration.progress_changed.connect(_on_migration_progress)


func scan_migration() -> Dictionary:
	return _migration.scan() if _migration != null else {}


func select_migration_target(path: String) -> Dictionary:
	return _migration.set_target(path) if _migration != null else {}


func import_media() -> void:
	if _migration != null and not _is_clearing:
		_migration.request_import()


func invalidate_usage() -> void:
	_cache_stats = {}
	_pending_plan = {}
	usage_invalidated.emit()


func refresh_stats() -> void:
	_cache_stats = _scan_cache_stats()


func plan_cleanup(mode: Dictionary) -> Dictionary:
	refresh_stats()
	var entries: Array[Dictionary] = []
	var raw_entries: Variant = _cache_stats.get("entries", [])
	if raw_entries is Array:
		entries.assign(raw_entries)
	_pending_plan = CachePolicy.create_cleanup_plan(entries, mode, int(Time.get_unix_time_from_system()))
	_pending_plan["tts_bytes"] = _cache_stats.get("assistant_tts_bytes", 0)
	return _pending_plan.duplicate(true)


func execute_cleanup(mode: Dictionary) -> Dictionary:
	_is_clearing = true
	if _migration != null and _migration.is_busy():
		_is_clearing = false
		return {"ok": false, "code": CODE_MIGRATION_BUSY, "skipped": []}
	var plan := _pending_plan
	_pending_plan = {}
	if plan.is_empty() or plan.mode != mode or not _current_scope():
		_is_clearing = false
		return {"ok": false, "code": "STALE_SCOPE"}
	var clear_history: bool = mode.get("kind") == CachePolicy.MODE_ALL_CACHE
	var scope := _scope
	var result: Error = await _clear_cache.call(scope, clear_history)
	if result != OK or scope != _scope or not _current_scope():
		_is_clearing = false
		return {"ok": false, "code": "CACHE_BUSY" if result == ERR_BUSY else CODE_HISTORY_CLEAR_FAILED}
	var outcome := CachePolicy.execute(plan, CachePolicy.remove_entry)
	outcome["history_cleared"] = clear_history
	if bool(outcome.get("ok", false)):
		invalidate_usage()
	refresh_stats()
	_is_clearing = false
	return outcome


## 暂时不启用：以下恢复备份接口仅供已隐藏的「恢复备份」卡片使用，保留以便功能恢复。
func get_history_directory() -> String:
	return _scoped_cache_directory("history") if not _scope.is_empty() else ""


func get_recovery_stats_snapshot(refresh: bool = false) -> Dictionary:
	var entries: Array[Dictionary] = []
	if refresh or _cache_stats.is_empty():
		entries = CachePolicy.scan_recovery(get_history_directory())
	else:
		entries.assign(_cache_stats.get("entries", []))
	var plan := CachePolicy.create_recovery_cleanup_plan(entries)
	var groups: Array[Dictionary] = []
	for list: Array in [plan.get("kept", []), plan.get("groups", [])]:
		for group: Dictionary in list:
			groups.append({
				"backup_id": group.get("backup_id", ""), "created_at": group.get("created_at", 0),
				"bytes": group.get("bytes", 0), "readable": group.get("readable", false),
			})
	return {
		"count": groups.size(), "bytes": int(plan.get("bytes", 0)) + int(plan.get("kept_bytes", 0)),
		"kept_count": plan.get("kept_count", 0), "kept_bytes": plan.get("kept_bytes", 0), "groups": groups,
	}


func plan_recovery_cleanup() -> Dictionary:
	var directory := get_history_directory()
	if CachePolicy.open_safe_history_directory(directory) == null:
		return {"ok": false, "code": "RECOVERY_DIRECTORY_UNAVAILABLE"}
	var plan := CachePolicy.create_recovery_cleanup_plan(CachePolicy.scan_recovery(directory))
	plan["directory"] = directory
	return plan


func execute_recovery_cleanup(plan: Dictionary) -> Dictionary:
	var directory := get_history_directory()
	if directory.is_empty() or directory != plan.get("directory", ""):
		return {"ok": false, "code": "STALE_SCOPE"}
	if _is_clearing:
		return {"ok": false, "code": "STORAGE_BUSY"}
	if is_migration_busy():
		return {"ok": false, "code": CODE_MIGRATION_BUSY}
	var current := plan_recovery_cleanup()
	if not current.get("ok", false):
		invalidate_usage()
		refresh_stats()
		return current
	_is_clearing = true
	var protected_ids: Array[String] = []
	for group: Dictionary in current.get("kept", []):
		protected_ids.append(str(group.get("backup_id", "")))
	var outcome := CachePolicy.execute_recovery_cleanup(
		plan, _remove_recovery_group.bind(directory, protected_ids)
	)
	invalidate_usage()
	refresh_stats()
	_is_clearing = false
	return outcome


func _remove_recovery_group(group: Dictionary, directory: String, protected_ids: Array[String]) -> Dictionary:
	if str(group.get("backup_id", "")) in protected_ids:
		return {"ok": false, "code": "RECOVERY_PROTECTED"}
	return CachePolicy.remove_recovery_group(directory, str(group.get("path", "")))


func extract_unsent(group_path: String) -> Dictionary:
	var directory := get_history_directory()
	if directory.is_empty() or group_path.get_file() != group_path:
		return {"ok": false, "code": "RECOVERY_SCOPE_UNKNOWN", "error": "不可提取，备份归属未知。", "entries": []}
	return CachePolicy.read_unsent_from_recovery(directory.path_join(group_path), _scope)


static func capacity_for(store: SettingsStore, scope: String) -> int:
	if store == null or scope.is_empty():
		return CachePolicy.DEFAULT_CAPACITY_MIB
	return CachePolicy.normalize_capacity_mib(store.get_value(SETTINGS_SECTION, scope, CachePolicy.DEFAULT_CAPACITY_MIB))


func load_capacity() -> int:
	_capacity_mib = capacity_for(_settings_store, _scope)
	return _capacity_mib


## 页面只读快照，不共享内部可变字典。
func get_usage_state() -> Dictionary:
	return {"is_clearing": _is_clearing}


func get_capacity_mib() -> int:
	return _capacity_mib


func get_cache_stats_snapshot() -> Dictionary:
	if _cache_stats.is_empty():
		return {}
	var result := _cache_stats.duplicate(true)
	result["audio_bytes"] = int(result.get("user_audio_bytes", 0))
	result["media_bytes"] = int(result.get("audio_bytes", 0)) + int(result.get("images_bytes", 0))
	result["limit_bytes"] = CachePolicy.compute_capacity_bytes(load_capacity())
	return result


func get_pending_plan() -> Dictionary:
	return _pending_plan.duplicate(true)


func _current_scope() -> bool:
	if _scope.is_empty() or not _clear_cache.is_valid():
		return false
	if not _media_paths.is_valid():
		return _directory.get_file() == _scope
	var paths: Dictionary = _media_paths.call()
	return str(paths.audio).get_file() == _scope and str(paths.images).get_file() == _scope


func can_cleanup() -> bool:
	return not _is_clearing and _current_scope()


func begin_cleanup() -> bool:
	if not can_cleanup() or is_migration_busy():
		return false
	_is_clearing = true
	return true


func cancel_cleanup() -> void:
	_is_clearing = false


func has_migration() -> bool:
	return _migration != null


func is_migration_busy() -> bool:
	return _migration != null and _migration.is_busy()


func get_migration_state() -> Dictionary:
	return _migration.get_state().duplicate(true) if _migration != null else {}


func get_migration_target() -> String:
	return _migration.get_target_path() if _migration != null else ""


func _persist_capacity(mib: int) -> Error:
	if _settings_store == null:
		return ERR_UNCONFIGURED
	var previous: Variant = _settings_store.get_value(
		SETTINGS_SECTION, _scope, CachePolicy.DEFAULT_CAPACITY_MIB
	)
	_settings_store.set_value(SETTINGS_SECTION, _scope, mib)
	var error: Error = _settings_store.save_settings()
	if error != OK:
		_settings_store.set_value(SETTINGS_SECTION, _scope, previous)
	return error


func _scan_cache_stats() -> Dictionary:
	if _media_paths.is_valid():
		var paths: Dictionary = _media_paths.call()
		return CachePolicy.scan(
			str(paths.get("audio", "")), str(paths.get("images", "")), _scoped_cache_directory("history")
		)
	return CachePolicy.scan(_directory, _scoped_cache_directory("images"), _scoped_cache_directory("history"))


func _scoped_cache_directory(kind: String) -> String:
	if _app_directory.is_empty():
		return ""
	var root := _app_directory.path_join(kind)
	if _scope.is_empty():
		return root
	return root.path_join(_scope)


func _on_migration_progress(state: Dictionary) -> void:
	var imported := int(state.get("imported", 0))
	if imported != _last_imported:
		_last_imported = imported
		if imported > 0:
			invalidate_usage()
	migration_progress_changed.emit(state)
