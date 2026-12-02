extends SceneTree
const Policy = preload("res://src/storage/cache_pruner.gd")
const Cache = preload("res://src/storage/audio_cache.gd")
const Samples = preload("res://tests/support/audio_samples.gd")

var failures: Array[String] = []


func _initialize() -> void:
	run.call_deferred()


func check(ok: bool, label: String) -> void:
	if not ok:
		failures.append(label)
		print("FAIL: ", label)


func run() -> void:
	var root := "user://cache-policy-%s" % Time.get_ticks_usec()
	DirAccess.make_dir_recursive_absolute(root)
	_check_capacity_options()
	_check_natural_months()
	_check_tts_protection(root)
	_check_lru_and_pinned(root)
	_check_preview_and_full_clear(root)
	remove_folder(root)
	print("Cache policy: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)


func _check_capacity_options() -> void:
	var options := Policy.capacity_options()
	check(options == [128, 256, 512, 1024], "capacity offers 128/256/512/1024 MiB")
	check(Policy.DEFAULT_CAPACITY_MIB == 512, "capacity default is 512 MiB")
	check(Policy.normalize_capacity_mib(null) == 512, "missing capacity falls back to 512")
	check(Policy.normalize_capacity_mib(999) == 512, "unknown capacity falls back to 512")
	check(Policy.normalize_capacity_mib(2048) == 512, "unsupported 2048 MiB capacity falls back to 512")
	check(Policy.normalize_capacity_mib(128) == 128 and Policy.normalize_capacity_mib(1024) == 1024,
		"known capacity values survive normalization")
	check(Policy.capacity_bytes(512) == 512 * 1024 * 1024, "capacity bytes use MiB")


func _check_natural_months() -> void:
	var march_end := Time.get_unix_time_from_datetime_dict(
		{"year": 2026, "month": 3, "day": 31, "hour": 12, "minute": 0, "second": 0})
	var one := Time.get_datetime_dict_from_unix_time(Policy.month_cutoff(march_end, 1))
	check(int(one.year) == 2026 and int(one.month) == 2 and int(one.day) == 28,
		"one natural month clamps March 31 to February 28")
	var three := Time.get_datetime_dict_from_unix_time(Policy.month_cutoff(march_end, 3))
	check(int(three.year) == 2025 and int(three.month) == 12 and int(three.day) == 31,
		"three natural months keep the calendar day")
	var six := Time.get_datetime_dict_from_unix_time(Policy.month_cutoff(march_end, 6))
	check(int(six.year) == 2025 and int(six.month) == 9 and int(six.day) == 30,
		"six natural months clamp to the target month length")


func _check_tts_protection(root: String) -> void:
	var cache = Cache.new(root.path_join("audio"), preload("res://tests/support/recording_logger.gd").new())
	check(cache.set_scope("https://policy.invalid", "alice") == OK, "policy scope created")
	var bytes := Samples.tone(0.1)
	var decoder = ClassDB.instantiate("PcmStreamDecoder")
	decoder.append(bytes)
	var status: Dictionary = decoder.finish()
	var wave: PackedFloat32Array = decoder.get_waveform(24)
	check(cache.begin("tts") == OK and cache.append("tts", bytes) == OK and cache.commit("tts", status, wave) == OK,
		"assistant TTS cache committed")
	var tts_path: String = cache.lookup("tts").path
	var dir: String = cache.get_directory()
	var user_bytes := Samples.tone(0.08)
	_write_pair(dir, "user", user_bytes, _user_manifest(user_bytes.size(), int(Time.get_unix_time_from_system()) - 40 * 86400))
	var entries := cache.get_entries()
	var tts := _first_entry(entries, Policy.CATEGORY_ASSISTANT_TTS)
	var user := _first_entry(entries, Policy.CATEGORY_USER_AUDIO)
	check(str(tts.get("category", "")) == Policy.CATEGORY_ASSISTANT_TTS and bool(tts.get("protected", false)),
		"existing Godot audio cache is classified as protected assistant_tts")
	check(str(user.get("category", "")) == Policy.CATEGORY_USER_AUDIO and not bool(user.get("protected", false)),
		"explicit user_audio metadata stays ordinary media")
	var stats := Policy.scan(dir, "", "")
	check(int(stats.assistant_tts_bytes) > 0 and int(stats.user_audio_bytes) > 0,
		"statistics separate protected TTS from user audio")
	check(cache.clear() == OK, "clear succeeds without deleting TTS")
	check(cache.lookup("tts").has("path"), "audio_cache.clear keeps assistant_tts")
	check(not FileAccess.file_exists(dir.path_join("user".sha256_text() + ".audio")),
		"audio_cache.clear removes only user_audio")
	check(cache.clear(30) == OK and cache.lookup("tts").has("path"),
		"age-based clear also leaves assistant_tts untouched")
	check(FileAccess.file_exists(tts_path), "TTS audio file remains on disk")


func _check_lru_and_pinned(root: String) -> void:
	var now := int(Time.get_unix_time_from_system())
	var entries := [
		{"path": "tts", "bytes": 1000, "category": Policy.CATEGORY_ASSISTANT_TTS,
			"protected": true, "pinned": false, "last_used": 1},
		{"path": "pinned", "bytes": 100, "category": Policy.CATEGORY_USER_AUDIO,
			"protected": false, "pinned": true, "last_used": 5},
		{"path": "old", "bytes": 100, "category": Policy.CATEGORY_USER_AUDIO,
			"protected": false, "pinned": false, "last_used": now - 60 * 86400},
		{"path": "new", "bytes": 50, "category": Policy.CATEGORY_USER_AUDIO,
			"protected": false, "pinned": false, "last_used": now - 86400},
	]
	var plan := Policy.capacity_plan(entries, 1150)
	check(int(plan.count) == 1 and str(plan.files[0].path) == "old",
		"capacity eviction picks the least recently used unpinned non-TTS file")
	check(not _plan_contains(plan, "tts") and not _plan_contains(plan, "pinned"),
		"capacity eviction skips TTS and pinned entries")
	var removed: Array[String] = []
	var outcome := Policy.execute(plan, func(entry):
		removed.append(str(entry.path))
		return OK)
	check(bool(outcome.ok) and removed == ["old"], "capacity execution removes only the planned entry")

	var monthly := Policy.plan(entries, Policy.mode_months(1), now)
	check(_plan_contains(monthly, "old") and not _plan_contains(monthly, "new"),
		"monthly cleanup uses last_used")
	check(not _plan_contains(monthly, "tts") and not _plan_contains(monthly, "pinned"),
		"monthly cleanup skips protected and pinned entries")

	var image_dir := root.path_join("images")
	DirAccess.make_dir_recursive_absolute(image_dir)
	var image_path := image_dir.path_join("sample.image")
	var image := FileAccess.open(image_path, FileAccess.WRITE)
	image.store_8(1)
	image.close()
	var scanned := Policy.scan("", image_dir, "")
	var image_entry := _entry_by_path(scanned.entries, image_path)
	check(int(image_entry.get("last_used", 0)) > 0,
		"files without last_used fall back to modification time")


func _check_preview_and_full_clear(root: String) -> void:
	var media_dir := root.path_join("media")
	DirAccess.make_dir_recursive_absolute(media_dir)
	var user_path := media_dir.path_join("user.audio")
	var user_manifest := media_dir.path_join("user.json")
	var image_path := media_dir.path_join("image.image")
	var tts_path := media_dir.path_join("tts.audio")
	var tts_manifest := media_dir.path_join("tts.json")
	var pinned_path := media_dir.path_join("pinned.audio")
	var pinned_manifest := media_dir.path_join("pinned.json")
	for path in [user_path, image_path, tts_path, pinned_path]:
		var file := FileAccess.open(path, FileAccess.WRITE)
		file.store_string("0123456789")
		file.close()
	_write_json(user_manifest, {"purpose": "user_audio", "last_used": 1})
	_write_json(tts_manifest, {"purpose": "assistant_tts", "last_used": 1})
	_write_json(pinned_manifest, {"purpose": "user_audio", "pinned": true, "last_used": 1})
	var entries := [
		{"path": user_path, "manifest_path": user_manifest, "bytes": 10,
			"category": Policy.CATEGORY_USER_AUDIO, "protected": false, "pinned": false, "last_used": 1},
		{"path": image_path, "bytes": 10, "category": Policy.CATEGORY_IMAGES,
			"protected": false, "pinned": false, "last_used": 1},
		{"path": tts_path, "manifest_path": tts_manifest, "bytes": 10,
			"category": Policy.CATEGORY_ASSISTANT_TTS, "protected": true, "pinned": false, "last_used": 1},
		{"path": pinned_path, "manifest_path": pinned_manifest, "bytes": 10,
			"category": Policy.CATEGORY_USER_AUDIO, "protected": false, "pinned": true, "last_used": 1},
		{"path": media_dir.path_join("history.db"), "bytes": 10,
			"category": Policy.CATEGORY_DATABASE, "protected": true, "pinned": false, "last_used": 1},
	]
	var preview := Policy.plan(entries, Policy.mode_all_cache(), int(Time.get_unix_time_from_system()))
	check(int(preview.count) == 2 and int(preview.bytes) == 20,
		"full cache preview counts only ordinary media")
	check(int(preview.protected_count) == 2 and int(preview.pinned_count) == 1 and int(preview.skipped_count) == 3,
		"preview reports protected and pinned skips")
	check(FileAccess.file_exists(user_path) and FileAccess.file_exists(image_path),
		"preview does not delete files")
	var outcome := Policy.execute(preview, func(entry): return Policy.remove_entry(entry))
	check(bool(outcome.ok) and not FileAccess.file_exists(user_path) and not FileAccess.file_exists(image_path),
		"confirmed full clear removes ordinary media")
	check(FileAccess.file_exists(tts_path) and FileAccess.file_exists(tts_manifest),
		"full clear preserves assistant_tts")
	check(FileAccess.file_exists(pinned_path) and FileAccess.file_exists(pinned_manifest),
		"full clear preserves pinned entries")
	check(not _plan_contains(preview, media_dir.path_join("history.db")),
		"database is excluded from the cleanup plan")
	# 图片 pin 由同名 .pin 标记文件表达，扫描与清理都必须跳过。
	var pinned_image := media_dir.path_join("kept.image")
	var image_file := FileAccess.open(pinned_image, FileAccess.WRITE)
	image_file.store_string("0123456789")
	image_file.close()
	FileAccess.open(media_dir.path_join("kept.pin"), FileAccess.WRITE).close()
	var scanned := Policy.scan("", media_dir, "")
	var kept := _entry_by_path(scanned.entries, pinned_image)
	check(bool(kept.get("pinned", false)), "image pin marker is reflected in statistics")
	var pinned_plan := Policy.plan(scanned.entries, Policy.mode_all_cache(), int(Time.get_unix_time_from_system()))
	check(not _plan_contains(pinned_plan, pinned_image), "pinned image is skipped by cleanup")


func _user_manifest(bytes: int, saved_at: int) -> Dictionary:
	var waveform: Array = []
	waveform.resize(24)
	waveform.fill(0.2)
	return {
		"version": 1, "sample_rate": 16000, "channels": 1, "bits": 16,
		"frames": 1600, "bytes": bytes, "waveform": waveform, "purpose": "user_audio",
		"saved_at_unix": saved_at,
	}


func _write_pair(directory: String, id: String, bytes: PackedByteArray, metadata: Dictionary) -> void:
	var stem := id.sha256_text()
	var audio := FileAccess.open(directory.path_join(stem + ".audio"), FileAccess.WRITE)
	audio.store_buffer(bytes)
	audio.close()
	_write_json(directory.path_join(stem + ".json"), metadata)


func _write_json(path: String, value: Dictionary) -> void:
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string(JSON.stringify(value))
	file.close()


func _first_entry(entries: Array, category: String) -> Dictionary:
	for entry in entries:
		if str(entry.get("category", "")) == category:
			return entry
	return {}


func _entry_by_path(entries: Array, path: String) -> Dictionary:
	for entry in entries:
		if str(entry.get("path", "")) == path:
			return entry
	return {}


func _plan_contains(plan: Dictionary, path: String) -> bool:
	for entry in plan.get("files", []):
		if str(entry.get("path", "")) == path:
			return true
	return false


func remove_folder(path: String) -> void:
	for folder in DirAccess.get_directories_at(path):
		remove_folder(path.path_join(folder))
	for file in DirAccess.get_files_at(path):
		DirAccess.remove_absolute(path.path_join(file))
	DirAccess.remove_absolute(path)
