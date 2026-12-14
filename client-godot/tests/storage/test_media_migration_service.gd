extends "res://tests/support/test_harness.gd"
## 验证跨账号媒体迁移的提交、失败回滚和提交后源文件清理。

const Service = preload("res://src/session/media_migration_service.gd")
const Migrator = preload("res://src/storage/media_directory_migrator.gd")
const Preferences = preload("res://src/application/client_preferences.gd")
const Settings = preload("res://src/storage/godot_settings_store.gd")
const AudioCache = preload("res://src/storage/audio_cache.gd")
const ImageCache = preload("res://src/storage/history_image_cache.gd")
const AccountScope = preload("res://src/domain/account_scope.gd")
const Controller = preload("res://src/session/cache_settings_controller.gd")

const SESSION := {
	"server": "http://127.0.0.1", "username": "test", "user_id": "one", "message_token": "local",
}

class FaultMigrator extends Migrator:
	var corrupt_second := false
	var fail_second := false
	var copies := 0
	var locked := ""

	func _copy_file(source: String, temporary: String) -> Error:
		copies += 1
		if copies != 2 or not (corrupt_second or fail_second):
			return super._copy_file(source, temporary)
		# 分别模拟写到一半报错、复制返回成功但发生等长破坏。
		var file := FileAccess.open(temporary, FileAccess.WRITE)
		file.store_string("ph" if fail_second else "xxxxx")
		file.close()
		return ERR_FILE_CANT_WRITE if fail_second else OK

	func _remove_file(path: String) -> Error:
		if path == locked:
			return ERR_FILE_CANT_WRITE
		return super._remove_file(path)


class FaultSettings extends Settings:
	var fail_save := false

	func save_settings() -> Error:
		if fail_save:
			return ERR_FILE_CANT_WRITE
		return super.save_settings()


var _service: Service
var _migrator: FaultMigrator
var _preferences: Preferences
var _settings: FaultSettings
var _audio: AudioCache
var _images: ImageCache
var _source: String
var _target: String
var _scope := AccountScope.cache_key(SESSION)
var _voice := "audio/" + _scope + "/voice.audio"
var _picture := "images/" + _scope + "/photo.image"
var _importing := false
var _events: Array[String] = []


func _run_all() -> void:
	for test: Callable in [
		_success, _copy_failure, _verification_failure, _save_failure, _cleanup_pending, _busy, _invalid_paths,
		_external_preference, _rollback_failure, _legacy_entry,
	]:
		_setup()
		test.call()
		_images.free()


func _setup() -> void:
	_source = _temp_dir("media-source")
	_target = _temp_dir("media-target")
	_importing = false
	_events.clear()
	_migrator = FaultMigrator.new()
	_settings = FaultSettings.new(_source.path_join("layout.cfg"))
	_preferences = Preferences.new()
	_preferences.configure(_settings)
	_audio = AudioCache.new(_source.path_join("audio"), null)
	_images = ImageCache.new(_source.path_join("images"), null)
	_eq(_audio.set_scope(_scope), OK, "audio scope")
	_images.start(SESSION)
	_eq(_images.get_directory(), _source.path_join("images").path_join(_scope), "image scope")
	_put(_source, _voice, "voice")
	_put(_source, _picture, "photo")
	_service = Service.new(
		_source, _migrator, _preferences, _audio, _images, func() -> bool: return _importing, _messages, null
	)
	_preferences.values_changed.connect(_service.on_preferences_changed)
	_service.refresh_requested.connect(_on_refresh)


func _messages() -> Array[Dictionary]:
	return [{"id": "voice"}, {"id": "photo"}]


func _put(directory: String, relative: String, content: String) -> void:
	var path := directory.path_join(relative)
	_eq(DirAccess.make_dir_recursive_absolute(path.get_base_dir()), OK, "prepare media directory")
	_write_text(path, content)


func _on_refresh(ids: Array[String]) -> void:
	_events.append("refresh")
	_eq(ids, ["voice", "photo"], "both message ids refreshed")
	var current := _service.get_media_root()
	_eq(_audio.get_directory(), current.path_join(_voice.get_base_dir()), "audio rebound before refresh")
	_eq(_images.get_directory(), current.path_join(_picture.get_base_dir()), "images rebound before refresh")
	var previous := _source if current == _target else _target
	_assert_content(previous)


func _assert_content(directory: String) -> void:
	_eq(_read_text(directory.path_join(_voice)), "voice", "audio intact")
	_eq(_read_text(directory.path_join(_picture)), "photo", "image intact")


func _assert_original() -> void:
	_assert_content(_source)
	_eq(_preferences.get_value("media_root"), "", "default preference retained")
	_eq(_service.get_media_root(), _source, "source remains active")
	_eq(_audio.get_root(), _source.path_join("audio"), "audio binding retained")
	_eq(_images.get_root(), _source.path_join("images"), "image binding retained")
	_check(_events.is_empty(), "no refresh on failure")


func _success() -> void:
	var other := "audio/" + "other".sha256_text() + "/other.audio"
	_put(_source, other, "other")
	_put(_target, _picture, "photo")
	_preferences.values_changed.connect(_check_commit)
	var controller := Controller.new(null)
	controller.set_personalization(Callable(), _service.get_media_root, _service.apply_media_root, Callable())
	controller.usage_invalidated.connect(func() -> void: _events.append("invalidate"))
	var result := controller.migrate_media_root(_target)
	_check(result.get("ok", false), "migration succeeds")
	_eq(result.get("code"), Migrator.CODE_OK, "all cleaned")
	_eq(result.get("target"), _target, "target returned")
	_eq(result.get("target_root"), _target, "settings page target")
	_eq(result.get("moved_files"), 3, "includes reused and other account files")
	_eq(result.get("moved_bytes"), 15, "verified bytes")
	_eq(_migrator.copies, 2, "identical file reused")
	_eq(_events, ["commit", "refresh", "invalidate"], "one commit and refresh before invalidation")
	_eq(controller.get_media_root(), _target, "controller reads new root")
	_assert_content(_target)
	_eq(_read_text(_target.path_join(other)), "other", "other account preserved")
	for relative: String in [_voice, _picture, other]:
		_check(not FileAccess.file_exists(_source.path_join(relative)), "old file cleaned: " + relative)


func _check_commit(_keys: Array[String]) -> void:
	_events.append("commit")
	_assert_content(_source)
	_assert_content(_target)
	_eq(_audio.get_root(), _source.path_join("audio"), "commit precedes rebind")
	var disk := Settings.new(_settings.file_path)
	_eq(disk.load_settings(), OK, "configuration persisted")
	_eq(disk.get_value("storage", "media_root"), _target, "persisted target")
	var nested := _service.apply_media_root(_source)
	_eq(nested.get("code"), Service.CODE_MIGRATION_BUSY, "reject synchronous reentry")


func _copy_failure() -> void:
	_migrator.fail_second = true
	_assert_stage_failure()


func _verification_failure() -> void:
	_migrator.corrupt_second = true
	_assert_stage_failure()


func _assert_stage_failure() -> void:
	var result := _service.apply_media_root(_target)
	_check(not result.get("ok", true), "partial or corrupt copy rejected")
	_eq(result.get("code"), Migrator.CODE_COPY_FAILED, "copy or verification failure")
	_eq(result.get("failed_relative"), _picture, "second copy failed")
	_check(result.get("rollback_ok", false), "staged files rolled back")
	for relative: String in [_voice, _picture]:
		var directory := _target.path_join(relative.get_base_dir())
		_check(DirAccess.get_files_at(directory).is_empty(), "no temporary or final copy left")
	_assert_original()
	_check(not FileAccess.file_exists(_settings.file_path), "no settings write before verification")


func _save_failure() -> void:
	_put(_target, _picture, "photo")
	_put(_target, "audio/unrelated", "keep")
	_settings.fail_save = true
	var result := _service.apply_media_root(_target)
	_check(not result.get("ok", true), "write failure rejected")
	_eq(result.get("code"), Service.CODE_SETTINGS_SAVE_FAILED, "save failure")
	_check(result.get("rollback_ok", false), "rollback complete")
	_check(not FileAccess.file_exists(_target.path_join(_voice)), "new target removed")
	_eq(_read_text(_target.path_join(_picture)), "photo", "identical target retained")
	_eq(_read_text(_target.path_join("audio/unrelated")), "keep", "unrelated target retained")
	_check(not FileAccess.file_exists(_source.path_join("audio/unrelated")), "no reverse migration")
	_assert_original()
	_settings.fail_save = false
	_check(_service.apply_media_root(_target).get("ok", false), "retry after rollback")


func _rollback_failure() -> void:
	_settings.fail_save = true
	_migrator.locked = _target.path_join(_voice)
	var result := _service.apply_media_root(_target)
	_check(not result.get("rollback_ok", true), "failed target removal reported")
	_check(FileAccess.file_exists(_migrator.locked), "locked copy remains")
	_check(not FileAccess.file_exists(_target.path_join(_picture)), "rollback continues after failure")
	_assert_original()


func _cleanup_pending() -> void:
	_migrator.locked = _source.path_join(_voice)
	var result := _service.apply_media_root(_target)
	_check(result.get("ok", false), "old file lock does not revert commit")
	_eq(result.get("code"), Migrator.CODE_SOURCE_CLEANUP_PENDING, "pending cleanup reported")
	_eq(result.get("cleanup_pending"), [_voice], "only locked file pending")
	_eq(_preferences.get_value("media_root"), _target, "target preference kept")
	_eq(_read_text(_migrator.locked), "voice", "locked source retained")
	_check(not FileAccess.file_exists(_source.path_join(_picture)), "other source cleaned")
	_assert_content(_target)
	_eq(_events, ["refresh"], "refresh retained")


func _busy() -> void:
	_eq(_audio.begin("pending"), OK, "start stream")
	_eq(_service.apply_media_root(_target).get("code"), Service.CODE_MEDIA_BUSY, "stream busy")
	_check(_audio.is_busy(), "pending stream preserved")
	_audio.abort_all()
	_importing = true
	_eq(_service.apply_media_root(_target).get("code"), Service.CODE_MEDIA_BUSY, "legacy import busy")
	_check(DirAccess.get_directories_at(_target).is_empty(), "busy rejection precedes planning")
	_assert_original()


func _invalid_paths() -> void:
	var overlap := _source.path_join("subdirectory")
	_eq(_service.apply_media_root(overlap).get("code"), Migrator.CODE_OVERLAPPING_OR_LINKED_PATH, "overlap")
	var protected := _target.path_join("accounts")
	_eq(_service.apply_media_root(protected).get("code"), Migrator.CODE_PROTECTED_PATH, "protected")
	_put(_target, _picture, "wrong")
	_eq(_service.apply_media_root(_target).get("code"), Migrator.CODE_TARGET_CONFLICT, "conflicting target")
	_eq(_migrator.copies, 0, "all conflicts checked before copying")
	_eq(_read_text(_target.path_join(_picture)), "wrong", "conflict untouched")
	_images.stop()
	_eq(_service.apply_media_root(_target).get("code"), "STALE_SCOPE", "mismatched scopes")
	_assert_original()


func _external_preference() -> void:
	_importing = true
	_eq(_preferences.save_values({"media_root": _target}), OK, "external preference write")
	_assert_original()
	_importing = false
	_eq(_preferences.save_values({"media_root": _target}), OK, "external migration")
	_assert_content(_target)
	_eq(_preferences.save_values({"media_root": ""}), OK, "restore default")
	_eq(_service.get_media_root(), _source, "default directory rebound")
	_assert_content(_source)
	_eq(_events, ["refresh", "refresh"], "each change handled once")


func _legacy_entry() -> void:
	var result := _migrator.migrate(_source, _target)
	_check(result.get("ok", false), "standalone migrate succeeds")
	_assert_content(_target)
	_check(not FileAccess.file_exists(_source.path_join(_voice)), "standalone migrate cleans source")
