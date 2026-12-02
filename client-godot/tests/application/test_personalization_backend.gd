extends SceneTree
## Offline personalization contracts; all disk fixtures belong to one temporary root.

const ClientPreferences = preload("res://src/application/client_preferences.gd")
const UiStyle = preload("res://src/application/ui_style.gd")
const SettingsStore = preload("res://src/storage/godot_settings_store.gd")
const LocalAssetStore = preload("res://src/storage/local_asset_store.gd")
const MediaDirectoryMigrator = preload("res://src/storage/media_directory_migrator.gd")
const ReplyAudio = preload("res://src/media/reply_audio.gd")
const AudioCache = preload("res://src/storage/audio_cache.gd")
const HistoryImages = preload("res://src/storage/history_images.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const RuntimeEnvironment = preload("res://src/platform/runtime_environment.gd")
const NetworkDefaults = preload("res://src/network/network_defaults.gd")
const HistorySyncPolicy = preload("res://src/session/history_sync_policy.gd")
const DynamicsStore = preload("res://src/storage/dynamics_store.gd")
const Database = preload("res://src/storage/sqlite_history_database.gd")
const AvatarFraming = preload("res://src/avatar/avatar_framing.gd")
const WindowGeometry = preload("res://src/storage/window_geometry.gd")
const RecordingLogger = preload("res://tests/support/recording_logger.gd")
const AudioSamples = preload("res://tests/support/audio_samples.gd")

var failures: Array[String] = []
var _root := ""


class FailingSettingsStore extends "res://src/storage/godot_settings_store.gd":

	var fail_save := false


	func save_settings() -> Error:
		if fail_save:
			return ERR_FILE_CANT_WRITE
		return super.save_settings()


func _initialize() -> void:
	run.call_deferred()


func check(ok: bool, label: String) -> void:
	if not ok:
		failures.append(label)
		print("FAIL: ", label)


func run() -> void:
	_root = ProjectSettings.globalize_path("user://personalization-backend-%s" % Time.get_ticks_usec())
	var created := DirAccess.make_dir_recursive_absolute(_root)
	check(created == OK, "create isolated backend fixture root")
	if created != OK:
		_finish()
		return
	_test_preference_defaults()
	_test_preference_persistence()
	_test_preference_rejection()
	_test_preference_rollback()
	_test_preference_resets()
	_test_preference_signals()
	_test_ui_style()
	_test_local_assets()
	_test_media_migration()
	_test_reply_audio()
	_test_audio_cache()
	_test_history_images()
	_test_client_log()
	_test_network_defaults()
	_test_history_page_size()
	_test_dynamics_retention()
	_test_avatar_framing()
	_test_window_geometry()
	_remove_tree(_root)
	check(not DirAccess.dir_exists_absolute(_root), "temporary backend directory is removed")
	_finish()


func _finish() -> void:
	print("Personalization backend: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)


func _preferences(name: String) -> ClientPreferences:
	var prefs := ClientPreferences.new()
	prefs.configure(SettingsStore.new(_root.path_join(name + ".cfg")))
	return prefs


func _observe_preferences(prefs: ClientPreferences) -> Dictionary:
	var observed := {"changed": [], "sections": []}
	prefs.changed.connect(func(keys: Array[String]) -> void: observed.changed.append(keys.duplicate()))
	prefs.section_changed.connect(func(section: String) -> void: observed.sections.append(section))
	return observed


func _test_preference_defaults() -> void:
	var prefs := _preferences("defaults")
	var expected := {
		"theme_mode": "light", "ui_style": "flat", "accent_preset": "tianyi",
		"chat_font_size": 14, "chat_density": "standard", "send_shortcut": "enter",
		"voice_auto_play": true, "voice_speed": 1.0, "avatar_fps": 60,
		"workspace_layout": "avatar_left", "cache_limit_mib": 512, "media_root": "",
		"debug_log_enabled": false, "network_timeout_profile": "standard",
		"history_page_size": 30, "dynamics_retention_days": 90,
	}
	for key in expected:
		check(prefs.get_value(key) == expected[key], "preference default: " + key)
		check(prefs.get_default(key) == expected[key], "declared default: " + key)
	check(prefs.get_value("unknown") == null, "unknown preference has no value")
	check(ClientPreferences.new().save_values({"theme_mode": "dark"}) == ERR_UNCONFIGURED,
		"unconfigured preferences cannot claim a successful save")
	var snapshot := prefs.get_all()
	snapshot.quick_prompts.clear()
	snapshot.theme_mode = "dark"
	check(prefs.get_value("quick_prompts").size() == 4, "snapshot arrays do not mutate defaults")
	check(prefs.get_value("theme_mode") == "light", "snapshot values do not mutate preferences")


func _test_preference_persistence() -> void:
	var prefs := _preferences("persistence")
	var updates := {
		"theme_mode": "dark", "ui_style": "crystal", "accent_preset": "yanhe",
		"send_shortcut": "ctrl_enter", "voice_auto_play": false, "voice_speed": 1.25,
		"avatar_fps": 30, "workspace_layout": "avatar_right", "cache_limit_mib": 256,
		"network_timeout_profile": "weak", "history_page_size": 50, "dynamics_retention_days": 365,
	}
	check(prefs.save_values(updates) == OK, "save valid preferences across every section")
	var reloaded := _preferences("persistence")
	for key in updates:
		check(reloaded.get_value(key) == updates[key], "reloaded preference: " + key)
	var store := SettingsStore.new(_root.path_join("persistence.cfg"))
	check(store.load_settings() == OK, "preference configuration is readable on disk")
	check(store.get_value("ui", "style") == "crystal", "legacy style mirror is persisted")
	check(store.get_value("ui", "cache_limit_mib") == 256, "legacy cache mirror is persisted")


func _test_preference_rejection() -> void:
	var prefs := _preferences("invalid")
	check(prefs.save_values({"theme_mode": "dark"}) == OK, "seed preference rejection baseline")
	var before := prefs.get_all()
	var digest := FileAccess.get_sha256(_root.path_join("invalid.cfg"))
	var observed := _observe_preferences(prefs)
	var invalid: Array[Dictionary] = [
		{"unknown": true}, {12: "dark"}, {"theme_mode": "sepia"}, {"voice_auto_play": "false"},
		{"voice_speed": 1.1}, {"chat_font_size": 100}, {"history_page_size": 0},
		{"voice_speed": NAN}, {"crystal_alpha": INF},
		{"theme_mode": "light", "network_timeout_profile": "invalid"},
	]
	for updates in invalid:
		check(prefs.save_values(updates) == ERR_INVALID_PARAMETER, "reject invalid batch: " + str(updates))
		check(prefs.get_all() == before, "invalid batch leaves all in-memory values unchanged")
	check(FileAccess.get_sha256(_root.path_join("invalid.cfg")) == digest, "invalid writes leave disk unchanged")
	check(_preferences("invalid").get_all() == before, "invalid writes remain rejected after reload")
	check(observed.changed.is_empty(), "invalid writes emit no changed signal")
	check(observed.sections.is_empty(), "invalid writes emit no section_changed signal")


func _test_preference_rollback() -> void:
	var store := FailingSettingsStore.new()
	store.file_path = _root.path_join("rollback.cfg")
	var prefs := ClientPreferences.new()
	prefs.configure(store)
	check(prefs.save_values({"ui_style": "crystal", "cache_limit_mib": 256, "voice_speed": 1.25}) == OK,
		"seed real disk state before injected save failure")
	var before := prefs.get_all()
	var digest := FileAccess.get_sha256(store.file_path)
	var observed := _observe_preferences(prefs)
	store.fail_save = true
	check(prefs.save_values({"ui_style": "flat", "cache_limit_mib": 128, "voice_speed": 1.5})
		== ERR_FILE_CANT_WRITE, "save returns the storage failure")
	check(prefs.get_all() == before, "failed save rolls back preference memory")
	check(store.get_value("appearance", "ui_style") == "crystal", "failed save restores canonical store value")
	check(store.get_value("ui", "style") == "crystal", "failed save restores legacy style mirror")
	check(store.get_value("ui", "cache_limit_mib") == 256, "failed save restores legacy cache mirror")
	check(store.get_value("voice", "voice_speed") == 1.25, "failed save restores other sections")
	check(prefs.reset_section("voice") == ERR_FILE_CANT_WRITE, "section reset propagates save failure")
	check(prefs.reset_all() == ERR_FILE_CANT_WRITE, "full reset propagates save failure")
	check(prefs.get_all() == before, "failed resets roll back preferences")
	check(FileAccess.get_sha256(store.file_path) == digest, "failed writes preserve disk bytes")
	check(observed.changed.is_empty(), "failed writes emit no changed signal")
	check(observed.sections.is_empty(), "failed writes emit no section_changed signal")
	store.fail_save = false
	check(store.save_settings() == OK, "restored store can save again")
	check(_preferences("rollback").get_all() == before, "later save cannot persist rolled-back values")


func _test_preference_resets() -> void:
	var prefs := _preferences("resets")
	check(prefs.save_values({"theme_mode": "dark", "voice_speed": 1.5, "history_page_size": 50}) == OK,
		"seed values for section and global reset")
	check(prefs.reset_section("appearance") == OK, "reset an existing section")
	check(prefs.get_section_values("appearance") == ClientPreferences.SECTIONS.appearance,
		"section reset restores every appearance value")
	check(prefs.get_value("voice_speed") == 1.5, "section reset preserves voice settings")
	check(prefs.get_value("history_page_size") == 50, "section reset preserves advanced settings")
	check(_preferences("resets").get_all() == prefs.get_all(), "section reset persists")
	check(prefs.reset_section("missing") == ERR_INVALID_PARAMETER, "unknown reset section is rejected")
	check(prefs.reset_all() == OK, "reset all sections")
	check(prefs.get_all() == ClientPreferences.defaults(), "global reset restores every default")
	check(_preferences("resets").get_all() == ClientPreferences.defaults(), "global reset persists after reload")


func _test_preference_signals() -> void:
	var prefs := _preferences("signals")
	var observed := _observe_preferences(prefs)
	var updates := {"theme_mode": "dark", "accent_preset": "aling", "voice_speed": 1.25}
	check(prefs.save_values(updates) == OK, "save a cross-section signal batch")
	check(observed.changed.size() == 1, "one changed signal per committed batch")
	check(observed.sections.size() == 2, "one section_changed signal per affected section")
	check(observed.sections.has("appearance"), "appearance section signal is emitted")
	check(observed.sections.has("voice"), "voice section signal is emitted")
	if not observed.changed.is_empty():
		var keys: Array = observed.changed[0]
		check(keys.size() == updates.size(), "changed signal contains only changed keys")
		for key in updates:
			check(keys.has(key), "changed signal includes: " + key)
	check(prefs.save_values(updates) == OK, "saving unchanged values succeeds")
	check(observed.changed.size() == 1, "unchanged values do not emit changed")
	check(observed.sections.size() == 2, "unchanged values do not emit section_changed")
	observed.changed.clear()
	observed.sections.clear()
	check(prefs.reset_section("appearance") == OK, "reset emits preference notifications")
	check(observed.changed.size() == 1, "section reset emits one committed batch")
	check(observed.sections == ["appearance"], "section reset notifies only its own section")
	observed.changed.clear()
	observed.sections.clear()
	check(prefs.reset_all() == OK, "global reset notifies remaining changed sections")
	check(observed.changed.size() == 1, "global reset emits one committed batch")
	check(observed.sections == ["voice"], "global reset notifies only sections with actual changes")


func _test_ui_style() -> void:
	var prefs := _preferences("style")
	var style := UiStyle.new()
	# Keep this test's theme mutations off the shared loaded theme resource.
	style._theme = style._theme.duplicate(true)
	style.set_preferences(prefs)
	check(style.get_theme_mode() == "light", "style reads initial light theme")
	check(not style.is_dark(), "light theme is not dark")
	check(style.get_accent_preset() == "tianyi", "style reads default accent")
	var updates := {"theme_mode": "dark", "accent_preset": "aling", "bubble_me_color": "#ffe1c2",
		"bubble_role_color": "#f5efe6", "chat_font_size": 16, "chat_density": "compact"}
	check(prefs.save_values(updates) == OK, "save custom style preferences")
	check(style.is_dark(), "connected preferences update dark theme automatically")
	check(style.get_theme_mode() == "dark", "style exposes selected theme mode")
	check(style.get_accent_preset() == "aling", "style exposes selected accent preset")
	check(style.accent_palette().accent == Color("ee0000"), "style reads selected accent color")
	check(style.get_bubble_me_color() == Color("ffe1c2"), "style reads own bubble color")
	check(style.get_bubble_role_color() == Color("f5efe6"), "style reads role bubble color")
	check(style.get_chat_font_size() == 16, "style reads chat font size")
	check(style.get_chat_density() == "compact", "style reads compact density")
	check(style.get_chat_spacing() == 6, "compact density changes chat spacing")
	_test_style_resync(style, prefs)


func _test_style_resync(style: UiStyle, prefs: ClientPreferences) -> void:
	style.set_preferences(null)
	check(prefs.save_values({"theme_mode": "light", "chat_density": "spacious"}) == OK,
		"save preferences while style is detached")
	check(style.is_dark(), "detaching preferences disconnects automatic synchronization")
	style.sync_from_preferences(prefs)
	check(not style.is_dark(), "explicit synchronization reads light theme")
	check(style.get_chat_density() == "spacious", "explicit synchronization reads density")
	check(style.get_chat_spacing() == 20, "spacious density changes chat spacing")
	style.set_preferences(prefs)
	check(prefs.reset_section("appearance") == OK, "restore appearance defaults")
	check(style.get_chat_font_size() == 14, "reconnected preferences update font size")
	check(style.get_chat_spacing() == 12, "standard density restores default spacing")
	style.set_preferences(null)


func _png_bytes() -> PackedByteArray:
	var image := Image.create(1, 1, false, Image.FORMAT_RGBA8)
	image.fill(Color("66ccff"))
	return image.save_png_to_buffer()


func _test_local_assets() -> void:
	var directory := _root.path_join("assets")
	var source := directory.path_join("source.png")
	var corrupt := directory.path_join("corrupt.png")
	_write_bytes(source, _png_bytes())
	_write_bytes(corrupt, "not a PNG".to_utf8_buffer())
	var assets := LocalAssetStore.new(directory)
	var imported: Dictionary = {}
	for slot in ["chat_wallpaper", "avatar_bg", "local_agent_avatar"]:
		var result := assets.import_image(slot, source)
		check(result.ok, "import valid PNG into: " + slot)
		imported[slot] = str(result.path)
		check(FileAccess.file_exists(result.path), "imported asset is saved: " + slot)
		check(assets.load_texture(result.path) != null, "imported texture loads: " + slot)
		check(not assets.import_image(slot, corrupt).ok, "reject corrupt replacement: " + slot)
		check(assets.load_texture(result.path) != null, "rejected replacement preserves asset: " + slot)
	var invalid := assets.import_image("../escape", source)
	check(not invalid.ok, "reject invalid asset slot")
	check(invalid.code == "INVALID_SLOT", "invalid slot returns explicit failure code")
	check(assets.clear_slot("../escape") == ERR_INVALID_PARAMETER, "reject invalid clear slot")
	check(assets.load_texture(corrupt) == null, "corrupt image cannot produce a texture")
	for slot in imported:
		check(assets.clear_slot(slot) == OK, "clear imported asset slot: " + slot)
		check(not FileAccess.file_exists(imported[slot]), "slot clear removes stored image: " + slot)
		check(assets.clear_slot(slot) == OK, "slot clear is idempotent: " + slot)
	check(FileAccess.file_exists(source), "slot cleanup never deletes the original selected file")


func _test_media_migration() -> void:
	var source := _root.path_join("migration/source")
	var target := _root.path_join("migration/target")
	var media := {"audio/scope/reply.audio": PackedByteArray([0, 1, 127, 255]),
		"images/scope/picture.image": _png_bytes()}
	var protected := {"accounts/user/token.bin": "private account", "account.cfg": "account config",
		"models/local/model.bin": "local model", "history/scope/history.db": "private history"}
	for relative in media:
		_write_bytes(source.path_join(relative), media[relative])
	for relative in protected:
		_write_bytes(source.path_join(relative), str(protected[relative]).to_utf8_buffer())
	var migrator := MediaDirectoryMigrator.new()
	var result := migrator.migrate(source, target)
	check(result.ok, "migrate audio and images to another media root")
	check(result.code == "OK", "migration completes source cleanup")
	check(result.moved_files == 2, "migration counts only media files")
	check(result.moved_bytes == media["audio/scope/reply.audio"].size()
		+ media["images/scope/picture.image"].size(), "migration counts all copied bytes")
	check(result.target_root == target, "migration reports the selected root")
	for relative in media:
		check(FileAccess.get_file_as_bytes(target.path_join(relative)) == media[relative],
			"migrated bytes remain intact: " + relative)
		check(not FileAccess.file_exists(source.path_join(relative)), "verified source media is removed: " + relative)
	_check_protected_media(source, target, protected)
	_test_migration_rejections(migrator, source, target)
	_check_protected_media(source, target, protected)


func _check_protected_media(source: String, target: String, protected: Dictionary) -> void:
	for relative in protected:
		check(FileAccess.file_exists(source.path_join(relative)), "protected source is never deleted: " + relative)
		check(FileAccess.get_file_as_string(source.path_join(relative)) == protected[relative],
			"protected source content is unchanged: " + relative)
		check(not FileAccess.file_exists(target.path_join(relative)), "protected data is never migrated: " + relative)
	for name in ["accounts", "models", "history"]:
		check(DirAccess.dir_exists_absolute(source.path_join(name)), "protected directory remains: " + name)
		check(not DirAccess.dir_exists_absolute(target.path_join(name)), "protected directory is not copied: " + name)


func _test_migration_rejections(migrator: MediaDirectoryMigrator, source: String, target: String) -> void:
	for invalid in ["", "relative/media", "/"]:
		check(not migrator.validate_target(invalid, source).ok, "reject invalid target: " + invalid)
	for name in ["accounts", "account.cfg", "models", "history", "credentials"]:
		var protected_target := source.path_join(name).path_join("new-media")
		var validation := migrator.validate_target(protected_target, source)
		check(not validation.ok, "reject protected target: " + name)
		check(validation.code == "PROTECTED_PATH", "protected target reports protection: " + name)
		check(not migrator.migrate(target, protected_target).ok, "migration rejects protected target: " + name)
	var overlap := migrator.migrate(source, source.path_join("nested"))
	check(not overlap.ok, "reject overlapping source and target")
	check(overlap.code == "OVERLAPPING_OR_LINKED_PATH", "overlap reports explicit failure code")
	var obstacle := _root.path_join("migration/obstacle")
	_write_bytes(obstacle, "ordinary file".to_utf8_buffer())
	check(not migrator.validate_target(obstacle.path_join("media"), source).ok,
		"reject a target whose parent is a file")


func _test_reply_audio() -> void:
	var audio := ReplyAudio.new(RecordingLogger.new())
	root.add_child(audio)
	check(audio.get_auto_play(), "reply audio starts with auto-play enabled")
	audio.set_auto_play(false)
	check(not audio.get_auto_play(), "reply audio disables auto-play")
	audio.set_playback_speed(1.25)
	check(is_equal_approx(audio.get_playback_speed(), 1.25), "reply audio accepts 1.25x playback")
	audio.pause_active_audio()
	audio.pause_active_audio()
	var state := audio.get_state()
	check(state.active_id.is_empty(), "pausing idle reply audio keeps no active reply")
	check(not state.playing, "pausing idle reply audio does not start playback")
	check(state.queued == 0, "changing audio preferences does not enqueue playback")
	check(not audio.is_tts_playing(), "disabled idle reply audio does not occupy output")
	audio.set_playback_speed(9.0)
	check(is_equal_approx(audio.get_playback_speed(), 1.25), "invalid playback speed preserves valid speed")
	audio.set_auto_play(true)
	check(audio.get_auto_play(), "auto-play can be enabled again")
	audio.reset()
	audio.free()


func _seed_audio(cache: AudioCache, id: String) -> void:
	# AudioCache consumes validated metadata; no native decoder or playback is needed here.
	var bytes := AudioSamples.tone(0.02, 8000)
	var status := {"ok": true, "finished": true, "input_bytes": bytes.size(),
		"sample_rate": 8000, "channels": 1, "bits": 16, "decoded_frames": 160}
	var waveform := PackedFloat32Array()
	waveform.resize(24)
	waveform.fill(0.2)
	check(cache.begin(id) == OK, "begin audio fixture: " + id)
	check(cache.append(id, bytes) == OK, "append audio fixture: " + id)
	check(cache.commit(id, status, waveform, "user_audio") == OK, "commit audio fixture: " + id)


func _test_audio_cache() -> void:
	var cache := AudioCache.new(_root.path_join("audio-old"), RecordingLogger.new())
	check(cache.set_scope("https://personalization.invalid", "tester") == OK, "open isolated audio scope")
	cache.set_max_scope_bytes(4096)
	check(cache.get_max_scope_bytes() == 4096, "audio cache accepts configured quota")
	_seed_audio(cache, "old")
	var old_directory := cache.get_directory()
	var old_file := old_directory.path_join("old".sha256_text() + ".audio")
	check(cache.begin("pending") == OK, "begin pending audio before root change")
	var next := _root.path_join("audio-new")
	cache.set_root(" " + next + "/ ")
	check(cache.get_root() == next, "audio root setter normalizes whitespace and trailing slash")
	check(cache.get_directory() == next.path_join(old_directory.get_file()), "audio root keeps account scope")
	check(not cache.is_busy(), "audio root change aborts pending writes")
	check(not FileAccess.file_exists(old_directory.path_join("pending".sha256_text() + ".part")),
		"audio root change removes the old pending file")
	check(FileAccess.file_exists(old_file), "audio root setter leaves old complete data for migration")
	_seed_audio(cache, "new")
	check(not cache.lookup("new").is_empty(), "new audio writes use the changed root")
	var audio_path := cache.get_directory().path_join("new".sha256_text() + ".audio")
	var manifest_path := cache.get_directory().path_join("new".sha256_text() + ".json")
	cache.set_max_scope_bytes(0)
	check(cache.lookup("new").is_empty(), "zero quota actually evicts user audio in the new scope")
	check(not FileAccess.file_exists(audio_path), "zero audio quota releases the audio file")
	check(not FileAccess.file_exists(manifest_path), "zero audio quota removes the manifest")
	cache.set_max_scope_bytes(-1)
	check(cache.get_max_scope_bytes() == 0, "negative audio quota is clamped to zero")
	cache.abort_all()


func _test_history_images() -> void:
	var images := HistoryImages.new(_root.path_join("images-old"), RecordingLogger.new())
	root.add_child(images)
	images.start({"server": "https://personalization.invalid", "username": "tester", "message_token": "fixture"})
	images.set_max_scope_bytes(4096)
	check(images.get_max_scope_bytes() == 4096, "history images accept configured quota")
	check(images.store_local("old", _png_bytes()) == OK, "write image in original root")
	var old_directory := images.get_directory()
	var generation := images.get_generation()
	var next := _root.path_join("images-new")
	images.set_root(" " + next + "/ ")
	check(images.get_root() == next, "history image root setter normalizes its path")
	check(images.get_directory() == next.path_join(old_directory.get_file()), "image root keeps account scope")
	check(images.get_generation() > generation, "image root change invalidates the previous generation")
	check(FileAccess.file_exists(old_directory.path_join("old".sha256_text() + ".image")),
		"image root setter leaves old data for migration")
	check(images.store_local("new", _png_bytes()) == OK, "new image writes use the changed root")
	var path := images.get_directory().path_join("new".sha256_text() + ".image")
	check(FileAccess.file_exists(path), "new image exists beneath the changed root")
	images.set_max_scope_bytes(0)
	check(not FileAccess.file_exists(path), "zero quota actually evicts the cached image")
	images.set_max_scope_bytes(-1)
	check(images.get_max_scope_bytes() == 0, "negative image quota is clamped to zero")
	images.stop()
	images.free()


func _test_client_log() -> void:
	var directory := _root.path_join("logs")
	var history := ClientLog.new(directory, 65536, RuntimeEnvironment.new())
	check(history.record_as("business", "app_started", {"phase": "starting"}) == OK, "create old run archive")
	var old_id := history.get_run_id()
	history.finish()
	var current := ClientLog.new(directory, 65536, RuntimeEnvironment.new())
	check(not current.is_debug_enabled(), "debug logging defaults off with empty launch arguments")
	check(current.record_as("business", "app_started", {"phase": "starting"}) == OK, "create current run archive")
	_test_debug_logging(current)
	var before := current.get_storage_stats()
	check(before.run_count == 2, "log stats include old and current runs")
	check(before.bytes > 0, "log stats include archive and metadata bytes")
	check(before.max_bytes == 65536, "log stats expose configured capacity")
	var result := current.clear_history_runs()
	check(result.ok, "clear historical log runs")
	check(result.removed_runs == 1, "exactly the old run is cleared")
	check(result.freed_bytes > 0, "log cleanup reports released bytes")
	check(not FileAccess.file_exists(directory.path_join(old_id + ".json")), "old run metadata is removed")
	check(not FileAccess.file_exists(directory.path_join(old_id + ".jsonl")), "old run archive is removed")
	var after := current.get_storage_stats()
	check(after.run_count == 1, "one current run remains after cleanup")
	check(before.bytes - after.bytes == result.freed_bytes, "log byte statistics agree with cleanup result")
	_check_current_log_preserved(current, directory)
	current.finish()
	check(current.clear_history_runs().removed_runs == 0, "even a closed current run is protected by its ID")


func _test_debug_logging(logger: ClientLog) -> void:
	var count := int(logger.get_stats().entries)
	var fields := {"level": "DEBUG", "phase": "receiving", "reply_id": "personalization"}
	logger.set_debug_enabled(false)
	check(logger.record_as("business", "audio_frames_received", fields) == OK, "disabled debug event is accepted")
	check(logger.get_stats().entries == count, "disabled debug event is not stored")
	logger.set_debug_enabled(true)
	check(logger.is_debug_enabled(), "debug logging can be enabled at runtime")
	check(logger.record_as("business", "audio_frames_received", fields) == OK, "enabled debug event is recorded")
	check(logger.get_stats().entries == count + 1, "enabled debug event reaches storage")
	logger.set_debug_enabled(false)
	check(not logger.is_debug_enabled(), "debug logging can be disabled again")


func _check_current_log_preserved(logger: ClientLog, directory: String) -> void:
	var id := logger.get_run_id()
	check(FileAccess.file_exists(directory.path_join(id + ".json")), "current run metadata survives cleanup")
	check(FileAccess.file_exists(directory.path_join(id + ".jsonl")), "current run archive survives cleanup")
	var runs := logger.list_runs()
	check(runs.size() == 1, "log listing retains exactly the current run")
	if not runs.is_empty():
		check(runs[0].id == id, "remaining log run has the current ID")
	var count := logger.read_entries().size()
	check(logger.record_as("business", "app_started", {"phase": "starting"}) == OK,
		"current archive remains writable after historical cleanup")
	check(logger.read_entries().size() == count + 1, "current archive remains readable after cleanup")


func _test_network_defaults() -> void:
	var original := NetworkDefaults.get_timeout_profile()
	var standard := NetworkDefaults.timeouts_for_profile("standard")
	var weak := NetworkDefaults.timeouts_for_profile("weak")
	var expected := {"http": 15.0, "media": 20.0, "image": 15.0, "model": 120.0, "probe": 5.0,
		"dns_ms": 5000, "tcp_ms": 5000, "tls_ms": 8000, "ws_ms": 10000, "cert_ms": 5000}
	check(standard == expected, "standard profile exposes documented timeout budgets")
	for key in expected:
		check(is_equal_approx(float(weak[key]), float(expected[key]) * 2.5), "weak timeout budget: " + key)
	NetworkDefaults.set_timeout_profile("standard")
	check(NetworkDefaults.http_timeout_seconds() == 15.0, "standard HTTP timeout is effective")
	check(NetworkDefaults.effective_timeout_ms(5000) == 5000, "standard millisecond timeout is effective")
	NetworkDefaults.set_timeout_profile("weak")
	check(NetworkDefaults.get_timeout_profile() == "weak", "weak profile setter takes effect")
	check(NetworkDefaults.http_timeout_seconds() == 37.5, "weak HTTP timeout is effective")
	check(NetworkDefaults.media_timeout_seconds() == 50.0, "weak media timeout is effective")
	check(NetworkDefaults.image_timeout_seconds() == 37.5, "weak image timeout is effective")
	check(NetworkDefaults.model_timeout_seconds() == 300.0, "weak model timeout is effective")
	check(NetworkDefaults.probe_timeout_seconds() == 12.5, "weak probe timeout is effective")
	check(NetworkDefaults.effective_timeout_ms(5000) == 12500, "weak millisecond timeout is effective")
	NetworkDefaults.set_timeout_profile("invalid")
	check(NetworkDefaults.get_timeout_profile() == "weak", "invalid timeout profile preserves current selection")
	NetworkDefaults.set_timeout_profile(original)
	check(NetworkDefaults.get_timeout_profile() == original, "restore original global timeout profile")


func _test_history_page_size() -> void:
	var original := HistorySyncPolicy.get_page_size()
	HistorySyncPolicy.set_page_size(30)
	check(HistorySyncPolicy.get_page_size() == 30, "history page size accepts 30")
	check(HistorySyncPolicy.valid_bounds(100, 70, 30, HistorySyncPolicy.get_page_size()),
		"30-item history page validates with configured request count")
	check(not HistorySyncPolicy.valid_bounds(100, 50, 50, HistorySyncPolicy.get_page_size()),
		"30-item history policy rejects an oversized page")
	HistorySyncPolicy.set_page_size(50)
	check(HistorySyncPolicy.get_page_size() == 50, "history page size accepts 50")
	check(HistorySyncPolicy.valid_bounds(100, 50, 50, HistorySyncPolicy.get_page_size()),
		"50-item history page validates with configured request count")
	HistorySyncPolicy.set_page_size(40)
	check(HistorySyncPolicy.get_page_size() == 50, "unsupported history page size is ignored")
	HistorySyncPolicy.set_page_size(original)
	check(HistorySyncPolicy.get_page_size() == original, "restore original global page size")


func _test_dynamics_retention() -> void:
	var database := Database.new()
	var opened := database.open(_root.path_join("dynamics"), "personalization".sha256_text())
	check(opened.ok, "open real SQLite connection for dynamic retention")
	if not opened.ok:
		database.close()
		return
	# Reuse the prepared connection while exercising DynamicsStore's own public setter.
	var store := DynamicsStore.new(database._access)
	var rows: Array[Dictionary] = [_dynamic_post("recent", 10), _dynamic_post("middle", 60),
		_dynamic_post("old", 180), _dynamic_post("expired", 400)]
	var saved := store.save_posts({"rows": rows, "retention_days": 365})
	check(saved.ok, "save relative-date dynamics with one-year retention")
	_check_stored_dynamic_ids(database._access, ["middle", "old", "recent"], "save prunes expired posts before load")
	_check_dynamic_ids(store, ["middle", "old", "recent"], "365-day retention removes only expired posts")
	store.set_retention_days(90)
	_check_dynamic_ids(store, ["middle", "recent"], "90-day setter removes the 180-day post")
	var restored := store.save_posts({"rows": rows, "retention_days": 365})
	check(restored.ok, "restore older fixture posts before testing payload override")
	_check_stored_dynamic_ids(database._access, ["middle", "old", "recent"], "payload restores one-year retention")
	var loaded := store.load({"retention_days": 30})
	check(loaded.ok, "load accepts a custom retention payload")
	_check_stored_dynamic_ids(database._access, ["recent"], "load removes older posts on its first call")
	_check_dynamic_ids(store, ["recent"], "30-day payload removes older posts")
	store.set_retention_days(365)
	check(store.save_posts({"rows": rows}).ok, "setter also controls retention during save")
	_check_stored_dynamic_ids(database._access, ["middle", "old", "recent"], "save applies the setter without a read")
	_check_dynamic_ids(store, ["middle", "old", "recent"], "365-day setter preserves recent-year posts")
	store.set_retention_days(1)
	_check_dynamic_ids(store, ["middle", "old", "recent"], "unsupported retention leaves the accepted policy unchanged")
	database.close()


func _dynamic_post(id: String, days_ago: int) -> Dictionary:
	var local_now: int = int(Time.get_unix_time_from_system()) + int(Time.get_time_zone_from_system().bias) * 60
	var created := Time.get_datetime_string_from_unix_time(local_now - days_ago * 86400).replace("T", " ")
	return {"id": id, "created_at": created, "author_type": "agent", "content": "retention fixture"}


func _check_dynamic_ids(store: DynamicsStore, expected: Array, label: String) -> void:
	var loaded := store.load({})
	check(loaded.ok, "load dynamics for: " + label)
	if not loaded.ok:
		return
	var ids: Array[String] = []
	for post in loaded.data.posts:
		ids.append(str(post.id))
	ids.sort()
	check(ids == expected, label)


func _check_stored_dynamic_ids(access: RefCounted, expected: Array, label: String) -> void:
	# Query without load(): a read must not repair missing cleanup in the operation under test.
	var queried: Dictionary = access.query("SELECT id FROM dynamic_posts ORDER BY id")
	check(queried.ok, "query stored dynamics for: " + label)
	if not queried.ok:
		return
	var ids: Array[String] = []
	for row in access.rows_of(queried):
		ids.append(str(row.id))
	check(ids == expected, label)


func _test_avatar_framing() -> void:
	var path := _root.path_join("framing.cfg")
	var framing := AvatarFraming.new(SettingsStore.new(path))
	check(is_equal_approx(framing.get_zoom(), 1.2), "framing exposes default zoom")
	check(framing.get_offset().is_equal_approx(Vector2(-0.02280702, 0.109756045)),
		"framing exposes default offset")
	framing.zoom_by(1.5)
	framing.pan_by(Vector2(20, -10), Vector2(200, 100))
	check(is_equal_approx(framing.get_zoom(), 1.8), "framing zoom getter follows zoom changes")
	check(framing.get_offset().is_equal_approx(Vector2(0.07719298, 0.009756045)),
		"framing offset getter follows pan changes")
	var state := framing.get_state()
	check(state == {"zoom": framing.get_zoom(), "offset": framing.get_offset()},
		"framing state contains the public zoom and offset")
	state.zoom = 99.0
	check(is_equal_approx(framing.get_zoom(), 1.8), "framing state snapshot does not mutate zoom")
	check(framing.save_settings() == OK, "save framing in isolated configuration")
	var restored := AvatarFraming.new(SettingsStore.new(path))
	check(restored.load_settings() == OK, "reload persisted framing")
	check(is_equal_approx(restored.get_zoom(), framing.get_zoom()), "framing zoom survives persistence")
	check(restored.get_offset().is_equal_approx(framing.get_offset()), "framing offset survives persistence")
	framing.reset()
	check(framing.get_state() == {"zoom": AvatarFraming.DEFAULT_ZOOM, "offset": AvatarFraming.DEFAULT_OFFSET},
		"framing reset restores the default state")


func _test_window_geometry() -> void:
	var path := _root.path_join("geometry/windows.cfg")
	var geometry := WindowGeometry.new(path)
	var saved := Rect2i(20, 30, 900, 700)
	var fallback := Rect2i(50, 60, 640, 480)
	var screens: Array[Rect2i] = []
	for key in ["main", "settings"]:
		check(geometry.write_layout(key, saved, true) == OK, "save window geometry: " + key)
		check(geometry.read_layout(key, fallback, Vector2i(100, 100), screens).rect == saved,
			"window geometry reads saved rectangle: " + key)
	check(FileAccess.file_exists(path), "window layout configuration exists before reset")
	check(geometry.reset_all() == OK, "reset all window geometry")
	check(not FileAccess.file_exists(path), "window reset removes the configuration file")
	for key in ["main", "settings"]:
		var result := geometry.read_layout(key, fallback, Vector2i(100, 100), screens)
		check(result.rect == fallback, "reset window returns fallback rectangle: " + key)
		check(not result.maximized, "reset window clears maximized state: " + key)
	check(geometry.reset_all() == OK, "window reset is idempotent for an absent file")


func _write_bytes(path: String, bytes: PackedByteArray) -> void:
	var created := DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	check(created == OK, "create fixture parent: " + path)
	if created != OK:
		return
	var file := FileAccess.open(path, FileAccess.WRITE)
	check(file != null, "open fixture file: " + path)
	if file == null:
		return
	file.store_buffer(bytes)
	file.flush()
	check(file.get_error() == OK, "write fixture bytes: " + path)
	file.close()


func _remove_tree(path: String) -> void:
	var owned := path == _root or path.begins_with(_root + "/")
	check(owned, "cleanup stays inside the test root")
	if not owned or not DirAccess.dir_exists_absolute(path):
		return
	for folder in DirAccess.get_directories_at(path):
		_remove_tree(path.path_join(folder))
	for file in DirAccess.get_files_at(path):
		check(DirAccess.remove_absolute(path.path_join(file)) == OK, "remove fixture file: " + file)
	check(DirAccess.remove_absolute(path) == OK, "remove fixture directory: " + path)
