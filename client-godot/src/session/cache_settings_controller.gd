extends RefCounted
## 磁盘统计、快照、清理和旧端媒体迁移；不依赖场景或控件。
const StorageService = preload("res://src/storage/storage_service.gd")
const MigrationPort = preload("res://src/storage/python_media_migration_port.gd")
const CachePolicy = preload("res://src/storage/cache_pruner.gd")
const AccountScope = preload("res://src/domain/account_scope.gd")
const SETTINGS_SECTION := "storage"
const SETTINGS_LAST_SCAN := "last_scan_at"
const SETTINGS_SNAPSHOT := "usage_snapshot"
const SETTINGS_CACHE_LIMIT := "cache_limit_mib"
const SNAPSHOT_VERSION := 1
signal usage_invalidated
signal migration_progress(state: Dictionary)
var _clear_cache: Callable
var _clearing := false
var _storage: StorageService
var _directory := ""
var _app_directory := ""
var _scan_generation := 0
var _migration: MigrationPort
var _last_imported := 0
var _settings_store: Resource
var _scope := ""
var _scanning := false
var _last_scan_at := 0
var _has_snapshot := false
var _capacity_mib := CachePolicy.DEFAULT_CAPACITY_MIB
var _pending_plan: Dictionary = {}
var _cache_stats: Dictionary = {}
var _log: RefCounted
var _preferences: RefCounted
var _capacity_changed: Callable
var _media_root_provider: Callable
var _media_root_migrator: Callable
var _media_paths: Callable

func set_personalization(preferences: RefCounted, capacity_changed: Callable,
		media_root_provider: Callable, media_root_migrator: Callable, media_paths: Callable) -> void:
	_preferences = preferences
	_capacity_changed = capacity_changed
	_media_root_provider = media_root_provider
	_media_root_migrator = media_root_migrator
	_media_paths = media_paths

func save_capacity(mib: int) -> Error:
	if mib not in CachePolicy.CAPACITY_OPTIONS_MIB:
		return ERR_INVALID_PARAMETER
	var error := _persist_capacity(mib)
	if error != OK:
		return error
	_capacity_mib = mib
	if _capacity_changed.is_valid():
		_capacity_changed.call(mib)
	invalidate_usage()
	return OK

func _persist_capacity(mib: int) -> Error:
	if _preferences != null:
		return _preferences.save_values({"cache_limit_mib": mib})
	if _settings_store == null:
		return ERR_UNCONFIGURED
	var previous: Variant = _settings_store.get_value(SETTINGS_SECTION, SETTINGS_CACHE_LIMIT, CachePolicy.DEFAULT_CAPACITY_MIB)
	_settings_store.set_value(SETTINGS_SECTION, SETTINGS_CACHE_LIMIT, mib)
	var error: Error = _settings_store.save_settings()
	if error != OK:
		_settings_store.set_value(SETTINGS_SECTION, SETTINGS_CACHE_LIMIT, previous)
	return error

func get_media_root() -> String:
	return str(_media_root_provider.call()) if _media_root_provider.is_valid() else _app_directory

func migrate_media_root(target: String) -> Dictionary:
	if not _media_root_migrator.is_valid():
		return {"ok": false, "code": "UNCONFIGURED"}
	var result: Dictionary = _media_root_migrator.call(target)
	if result.get("ok", false):
		invalidate_usage()
	return result

func get_cache_stats() -> Dictionary:
	refresh_stats()
	var result := _cache_stats.duplicate(true)
	result.audio_bytes = int(result.get("user_audio_bytes", 0)) + int(result.get("assistant_tts_bytes", 0))
	result.total_bytes = result.audio_bytes + int(result.get("images_bytes", 0))
	result.limit_bytes = CachePolicy.capacity_bytes(load_capacity())
	return result

func _is_renderable(root_data: Dictionary, cache_data: Dictionary) -> bool:
	var client := int(root_data.get("directory_bytes", -1))
	var total := int(root_data.get("total_bytes", -1))
	var free := int(root_data.get("free_bytes", -1))
	return client >= 0 and total > 0 and free >= 0 and free <= total


func _valid_snapshot(snapshot: Variant) -> bool:
	if not snapshot is Dictionary:
		return false
	if int(snapshot.get("version", 0)) != SNAPSHOT_VERSION:
		return false
	if str(snapshot.get("scope", "")) != _scope:
		return false
	return _valid_snapshot_bytes(snapshot)


func _valid_snapshot_bytes(snapshot: Dictionary) -> bool:
	for key in ["app_bytes", "total_bytes", "free_bytes", "account_bytes"]:
		var value: Variant = snapshot.get(key)
		if not (value is int or value is float):
			return false
	var app_bytes := int(snapshot.app_bytes)
	var total_bytes := int(snapshot.total_bytes)
	var free_bytes := int(snapshot.free_bytes)
	var account_bytes := int(snapshot.account_bytes)
	if app_bytes < 0 or total_bytes <= 0 or free_bytes < 0:
		return false
	return free_bytes <= total_bytes and account_bytes >= -1


func _persist_usage(root_data: Dictionary, cache_data: Dictionary) -> void:
	if _settings_store == null:
		return
	_settings_store.set_value(SETTINGS_SECTION, SETTINGS_LAST_SCAN, _last_scan_at)
	_settings_store.set_value(SETTINGS_SECTION, SETTINGS_SNAPSHOT, _snapshot(root_data, cache_data) if _has_snapshot else {})
	var error: Error = _settings_store.save_settings()
	if error != OK and _log != null:
		_log.warn("settings_save_failed", {"code": "SETTINGS_SAVE_FAILED", "phase": "failed", "detail": "storage usage snapshot save failed: %s" % error_string(error)})


func _snapshot(root_data: Dictionary, cache_data: Dictionary) -> Dictionary:
	return {
		"version": SNAPSHOT_VERSION,
		"scope": _scope,
		"app_bytes": int(root_data.get("directory_bytes", -1)),
		"total_bytes": int(root_data.get("total_bytes", -1)),
		"free_bytes": int(root_data.get("free_bytes", -1)),
		"account_bytes": int(cache_data.get("directory_bytes", -1)),
	}


func _query_directory(path: String) -> Dictionary:
	if _storage == null or path.is_empty():
		return {"directory_bytes":-1, "total_bytes":-1, "free_bytes":-1}
	return _storage.query_directory(path)


func _scan_cache_stats() -> Dictionary:
	if _media_paths.is_valid():
		var paths: Dictionary = _media_paths.call()
		return CachePolicy.scan(str(paths.audio), str(paths.images), _scoped_cache_directory("history"))
	return CachePolicy.scan(_directory, _scoped_cache_directory("images"), _scoped_cache_directory("history"))

func _current_audio_directory() -> String:
	if _media_paths.is_valid():
		var paths: Dictionary = _media_paths.call()
		return str(paths.audio)
	return _directory


func _scoped_cache_directory(kind: String) -> String:
	if _app_directory.is_empty():
		return ""
	var root := _app_directory.path_join(kind)
	if _scope.is_empty():
		return root
	var parts := _scope.split("\n", true, 1)
	if parts.size() < 2:
		return root
	var key := AccountScope.compute_key(parts[0], parts[1])
	return root if key.is_empty() else root.path_join(key)

func configure(clear_cache: Callable, storage_service: StorageService, cache_directory: String, migration: MigrationPort, app_data_directory: String, settings_store: Resource, scope: String) -> void:
	_clear_cache = clear_cache
	_storage = storage_service
	_directory = cache_directory
	_app_directory = app_data_directory if not app_data_directory.is_empty() else cache_directory
	_settings_store = settings_store
	_scope = scope
	_scan_generation += 1
	_scanning = false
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

func _on_migration_progress(state: Dictionary) -> void:
	var imported := int(state.get("imported", 0))
	if imported != _last_imported:
		_last_imported = imported
		if imported > 0:
			invalidate_usage()
	migration_progress.emit(state)

func scan_migration() -> Dictionary:
	return _migration.scan() if _migration != null else {}

func select_migration_target(path: String) -> Dictionary:
	return _migration.set_target(path) if _migration != null else {}

func import_media() -> void:
	if _migration != null and not _clearing:
		_migration.request_import()

func begin_scan() -> int:
	if _scanning:
		return -1
	_scan_generation += 1
	_scanning = true
	return _scan_generation

func complete_scan(generation: int) -> Dictionary:
	if generation != _scan_generation:
		return {}
	var root_directory := _app_directory if not _app_directory.is_empty() else _directory
	var root_data := _query_directory(root_directory)
	var cache_data := _query_directory(_current_audio_directory())
	_scanning = false
	_has_snapshot = _is_renderable(root_data, cache_data)
	_last_scan_at = int(Time.get_unix_time_from_system())
	_cache_stats = _scan_cache_stats()
	_persist_usage(root_data, cache_data)
	return {"root": root_data, "cache": cache_data}

func load_usage() -> Dictionary:
	_last_scan_at = 0
	_has_snapshot = false
	if _settings_store == null:
		return {}
	var saved_at: Variant = _settings_store.get_value(SETTINGS_SECTION, SETTINGS_LAST_SCAN, 0)
	if saved_at is int or saved_at is float:
		_last_scan_at = maxi(0, int(saved_at))
	var snapshot: Variant = _settings_store.get_value(SETTINGS_SECTION, SETTINGS_SNAPSHOT, {})
	if _last_scan_at <= 0 or not _valid_snapshot(snapshot):
		_last_scan_at = 0
		return {}
	_has_snapshot = true
	return {"root": {"directory_bytes": int(snapshot.app_bytes), "total_bytes": int(snapshot.total_bytes), "free_bytes": int(snapshot.free_bytes)}, "cache": {"directory_bytes": int(snapshot.account_bytes)}}

func invalidate_usage() -> void:
	_scan_generation += 1
	_scanning = false
	_last_scan_at = 0
	_has_snapshot = false
	_persist_usage({}, {})
	usage_invalidated.emit()

func refresh_stats() -> void:
	_cache_stats = _scan_cache_stats()

func preview(mode: Dictionary) -> Dictionary:
	if _cache_stats.is_empty() or not bool(_cache_stats.get("ok", false)):
		refresh_stats()
	_pending_plan = CachePolicy.plan(_cache_stats.get("entries", []), mode, int(Time.get_unix_time_from_system()))
	return _pending_plan

func execute_cleanup(mode: Dictionary) -> Dictionary:
	if _migration != null and _migration.is_busy():
		return {"ok": false, "code": "MIGRATION_BUSY", "skipped": []}
	var plan := _pending_plan if not _pending_plan.is_empty() else preview(mode)
	var outcome := CachePolicy.execute(plan, func(entry): return CachePolicy.remove_entry(entry))
	_pending_plan = {}
	if str(plan.get("mode", mode).get("kind", "")) == CachePolicy.MODE_ALL_CACHE and _clear_cache.is_valid():
		var result: Error = _clear_cache.call(0)
		if result != OK:
			outcome.ok = false
			outcome.code = "HISTORY_CLEAR_FAILED"
	if bool(outcome.get("ok", false)):
		invalidate_usage()
	refresh_stats()
	return outcome


func load_capacity() -> int:
	var stored: Variant = CachePolicy.DEFAULT_CAPACITY_MIB
	if _settings_store != null:
		stored = _settings_store.get_value(SETTINGS_SECTION, SETTINGS_CACHE_LIMIT, CachePolicy.DEFAULT_CAPACITY_MIB)
	_capacity_mib = CachePolicy.normalize_capacity_mib(stored)
	return _capacity_mib
