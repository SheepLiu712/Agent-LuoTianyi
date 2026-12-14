extends RefCounted
## 协调所有账号的媒体目录迁移、偏好提交与失败回滚，按当前作用域重绑缓存并刷新消息。

signal refresh_requested(ids: Array[String])

const Migrator = preload("res://src/storage/media_directory_migrator.gd")
const Preferences = preload("res://src/application/client_preferences.gd")
const AudioCache = preload("res://src/storage/audio_cache.gd")
const HistoryImageCache = preload("res://src/storage/history_image_cache.gd")
const ClientLog = preload("res://src/logging/client_log.gd")

const CODE_MIGRATION_BUSY := "MIGRATION_BUSY"
const CODE_MEDIA_BUSY := "MEDIA_BUSY"
const CODE_SETTINGS_SAVE_FAILED := "SETTINGS_SAVE_FAILED"
const CODE_REBIND_FAILED := "MEDIA_REBIND_FAILED"

var _migrator: Migrator
var _preferences: Preferences
var _audio: AudioCache
var _images: HistoryImageCache
var _import_busy: Callable
var _messages: Callable
var _log: ClientLog
var _data_root: String
var _root: String
var _saved_root := ""
var _is_migrating := false


func _init(
	data_root: String, migrator: Migrator, preferences: Preferences,
	audio: AudioCache, images: HistoryImageCache, import_busy: Callable, messages: Callable, log: ClientLog
) -> void:
	_data_root = data_root
	_root = data_root
	_migrator = migrator
	_preferences = preferences
	_audio = audio
	_images = images
	_import_busy = import_busy
	_messages = messages
	_log = log
	var saved := str(_preferences.get_value(Preferences.KEY_MEDIA_ROOT))
	if saved.is_empty():
		return
	var validated := _migrator.ensure_media_target(saved, _data_root)
	if validated.get("ok", false):
		_saved_root = saved
		_set_roots(str(validated.get("normalized_path", "")))


func get_media_root() -> String:
	return _root


func apply_media_root(target_dir: String) -> Dictionary:
	if _is_migrating:
		return Migrator.result_for(false, CODE_MIGRATION_BUSY, target_dir)
	_is_migrating = true
	var result := _migrate(target_dir)
	_is_migrating = false
	return result


## reset_all 等外部写入在通知前已落盘，失败时恢复上次生效的偏好（包括默认值空串）。
func on_preferences_changed(keys: Array[String]) -> void:
	if _is_migrating or Preferences.KEY_MEDIA_ROOT not in keys:
		return
	var result := apply_media_root(str(_preferences.get_value(Preferences.KEY_MEDIA_ROOT)))
	if not result.get("ok", false):
		_is_migrating = true
		_restore_preference()
		_is_migrating = false


func _migrate(target_dir: String) -> Dictionary:
	var use_default := target_dir.strip_edges().is_empty()
	var target := _data_root if use_default else target_dir
	if _audio.is_busy() or _images.is_busy() or _import_busy.call():
		return Migrator.result_for(false, CODE_MEDIA_BUSY, target)
	var scope := _audio.get_directory().get_file()
	if scope != _images.get_directory().get_file():
		return Migrator.result_for(false, "STALE_SCOPE", target)
	var batch := _migrator.plan(_root, target, _data_root, scope)
	var staged := _migrator.stage(batch)
	if not staged.get("ok", false):
		return staged
	var preference := "" if use_default else batch.target
	if _save_preference(preference) != OK:
		return _migrator.rollback_stage(batch, CODE_SETTINGS_SAVE_FAILED)
	var previous := _root
	if not _set_roots(batch.target):
		var restored := _set_roots(previous)
		if not _restore_preference() or not restored:
			var failure := Migrator.result_for(false, CODE_REBIND_FAILED, batch.target)
			failure["rollback_ok"] = false
			return failure
		return _migrator.rollback_stage(batch, CODE_REBIND_FAILED)
	_saved_root = preference
	var ids: Array[String] = []
	for message: Dictionary in _messages.call():
		ids.append(str(message.get("id", "")))
	refresh_requested.emit(ids)
	return _migrator.cleanup_source(batch)


func _set_roots(target: String) -> bool:
	var audio := target.path_join("audio")
	var images := target.path_join("images")
	_audio.set_root(audio)
	if _audio.get_root() != audio:
		return false
	_images.set_root(images)
	if _images.get_root() != images:
		return false
	_root = target
	return true


func _save_preference(value: String) -> Error:
	if _preferences.get_value(Preferences.KEY_MEDIA_ROOT) == value:
		return OK
	return _preferences.save_values({Preferences.KEY_MEDIA_ROOT: value})


func _restore_preference() -> bool:
	var error := _save_preference(_saved_root)
	if error != OK and _log != null:
		_log.record_as("business", "settings_save_failed", {
			"code": CODE_SETTINGS_SAVE_FAILED, "phase": "failed", "level": "WARN",
			"detail": "Media root preference rollback failed: " + error_string(error),
		})
	return error == OK
