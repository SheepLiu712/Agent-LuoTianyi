extends SceneTree
## Python 媒体导入：定位口径、语音/图片原子写入、幂等、换源与账号比对。

const Locator = preload("res://src/storage/python_client_locator.gd")
const Import = preload("res://src/storage/audio_import.gd")
const ImageImport = preload("res://src/storage/image_import.gd")
const Wav = preload("res://src/storage/wav_metadata.gd")
const Cache = preload("res://src/storage/audio_cache.gd")
const Migration = preload("res://src/storage/python_media_migration.gd")
const Store = preload("res://src/storage/godot_settings_store.gd")
const Samples = preload("res://tests/support/audio_samples.gd")
const RecordingLogger = preload("res://tests/support/recording_logger.gd")

const UUID_A := "11111111-2222-4333-8444-555555555555"
const UUID_B := "66666666-7777-4888-9999-aaaaaaaaaaaa"
const UUID_C := "bbbbbbbb-cccc-4ddd-8eee-ffffffffffff"
const UUID_D := "dddddddd-eeee-4fff-8aaa-bbbbbbbbbbbb"
const UUID_E := "eeeeeeee-1111-4222-8333-444444444444"
const UUID_F := "ffffffff-2222-4333-8444-555555555555"
const UUID_G := "a0a0a0a0-1111-4222-8333-444444444444"
const UUID_H := "b0b0b0b0-2222-4333-8444-555555555555"
const UUID_I := "c0c0c0c0-3333-4444-8555-666666666666"
const UUID_J := "d0d0d0d0-4444-4555-8666-777777777777"
const UUID_K := "e0e0e0e0-5555-4666-8777-888888888888"
const UUID_L := "f0f0f0f0-6666-4777-8888-999999999999"
const UUID_M := "a1a1a1a1-7777-4888-8999-aaaaaaaaaaaa"
const UUID_N := "b1b1b1b1-8888-4999-8aaa-bbbbbbbbbbbb"
const UUID_O := "c1c1c1c1-9999-4aaa-8bbb-cccccccccccc"
const UUID_P := "d1d1d1d1-aaaa-4bbb-8ccc-dddddddddddd"
const UUID_Q := "e1e1e1e1-bbbb-4ccc-8ddd-eeeeeeeeeeee"
const UUID_R := "f1f1f1f1-cccc-4ddd-8eee-ffffffffffff"
const UUID_S := "a2a2a2a2-dddd-4eee-8fff-111111111111"
const UUID_T := "b2b2b2b2-eeee-4fff-8000-222222222222"

var failures: Array[String] = []
var _root := ""
var _client := ""
var _audio_sources := ""
var _image_sources := ""
var _audio_cache: RefCounted
var _audio_dir := ""
var _image_dir := ""
var _migration: Node
var _landed: Dictionary = {"audio":[], "image":[]}
var _cache_parent := ""
var _cache_root := ""
var _wrong_cache := ""
var _wal_cache := ""
var _wal_db: Object
var _previous_local := ""
var _previous_app := ""


func _initialize() -> void:
	run.call_deferred()


func check(ok: bool, label: String) -> void:
	if not ok:
		failures.append(label)
		print("FAIL: ", label)


func run() -> void:
	_root = "user://python-media-%d" % Time.get_ticks_usec()
	var absolute_root := ProjectSettings.globalize_path(_root)
	DirAccess.make_dir_recursive_absolute(absolute_root)
	_previous_local = OS.get_environment("LOCALAPPDATA")
	_previous_app = OS.get_environment("APPDATA")
	OS.set_environment("LOCALAPPDATA", absolute_root.path_join("profile"))
	_client = _root.path_join("python")
	_audio_sources = _client.path_join("temp/tts_output")
	_image_sources = _client.path_join("temp/images")
	_audio_cache = Cache.new(_root.path_join("audio"), RecordingLogger.new())
	check(_audio_cache.set_scope("https://migrate.invalid", "alice") == OK, "cache scope created")
	_audio_dir = _audio_cache.get_directory()
	_image_dir = _root.path_join("images")
	_make_client()
	test_locator()
	test_audio_import()
	test_image_import()
	await test_incremental()
	await test_bulk()
	await test_history_image_source()
	test_settings()
	test_cache_scope()
	_make_cache_fixtures()
	test_cache_locator()
	await test_cache_migration()
	await test_wal_cache()
	test_cache_without_epoch()
	_migration.stop()
	check(_migration.get_state().mode == "idle", "stop returns the migrator to idle")
	_migration.queue_free()
	await process_frame
	_restore_environment()
	remove_folder(_root)
	print("Python media migration: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)


func _make_client() -> void:
	DirAccess.make_dir_recursive_absolute(_audio_sources)
	DirAccess.make_dir_recursive_absolute(_image_sources)
	var model := _client.path_join("res/live2d/models/luo/model.model3.json")
	DirAccess.make_dir_recursive_absolute(model.get_base_dir())
	_write_text(model, "{}")
	_write_text(_client.path_join("config/config.json"), JSON.stringify({
		"is_debug":false,
		"release_config":{"base_url":"https://client.invalid"},
		"live2d":{"model":{"model_path":"res/live2d/models/luo/model.model3.json"}},
	}))
	_write_text(_client.path_join("temp/user.json"), JSON.stringify({
		"username":"alice", "auto_login":true, "server_url":"https://client.invalid",
	}))


func test_locator() -> void:
	var result := Locator.inspect(_client.path_join("Chat with Luotianyi.exe"))
	check(result.ok and result.root == _client, "exe path resolves to its directory")
	check(result.has_audio and result.has_images, "cache subdirectories detected")
	check(result.account.username == "alice", "account username read without decrypting")
	check(not Locator.inspect(_root.path_join("missing")).ok, "missing directory rejected")
	var other := _root.path_join("other")
	DirAccess.make_dir_recursive_absolute(other)
	_write_text(other.path_join("logs/AgentLuo.log"), "x")
	check(not Locator.inspect(other).ok, "logs-only directory rejected")
	check(Locator.is_uuid(UUID_A) and not Locator.is_uuid("not-a-uuid"), "uuid filter is strict")


func test_audio_import() -> void:
	var bytes := Samples.tone(0.05)
	check(Wav.describe(bytes).ok, "valid wav header accepted")
	var path := _write_audio(UUID_A)
	check(not Import.has_entry(_audio_dir, UUID_A), "audio entry absent before import")
	var first: Dictionary = Import.import_file(_audio_dir, UUID_A, path)
	check(first.status == "imported", "first audio import lands")
	check(Import.has_entry(_audio_dir, UUID_A), "audio entry exists after import")
	var entry: Dictionary = _audio_cache.lookup(UUID_A)
	check(not entry.is_empty() and is_equal_approx(float(entry.duration), 0.05), "imported audio is visible")
	var second: Dictionary = Import.import_file(_audio_dir, UUID_A, path)
	check(second.status == "skipped" and second.code == "ALREADY_CACHED", "audio re-import never overwrites")
	var broken := _root.path_join("broken.wav")
	_write_bytes(broken, bytes.slice(0, 200))
	check(Import.import_file(_audio_dir, UUID_B, broken).code == "TRUNCATED_AUDIO", "truncated audio rejected")
	check(Import.import_file(_audio_dir, "not-a-uuid", path).code == "INVALID_INPUT", "non-uuid audio rejected")


func test_image_import() -> void:
	var path := _write_png(UUID_A)
	var target := _image_dir.path_join(UUID_A.sha256_text() + ".image")
	check(not ImageImport.has_entry(_image_dir, UUID_A), "image entry absent before import")
	var first: Dictionary = ImageImport.import_file(_image_dir, UUID_A, path)
	check(first.status == "imported" and FileAccess.file_exists(target), "image import lands as account cache")
	check(ImageImport.has_entry(_image_dir, UUID_A), "image entry exists after import")
	check(not FileAccess.file_exists(target + ".import.tmp"), "image import leaves no temporary file")
	var second: Dictionary = ImageImport.import_file(_image_dir, UUID_A, path)
	check(second.status == "skipped" and second.code == "ALREADY_CACHED", "image re-import never overwrites")
	var gif := _image_sources.path_join(UUID_Q + ".gif")
	_write_bytes(gif, _gif_bytes())
	check(Locator.find_image(_image_sources, UUID_Q) == gif, "gif is indexable")
	var gif_result: Dictionary = ImageImport.import_file(_image_dir, UUID_Q, gif)
	check(gif_result.status == "imported", "gif image imported")
	check(FileAccess.file_exists(_image_dir.path_join(UUID_Q.sha256_text() + ".image")), "gif lands in account cache")
	var bmp := _image_sources.path_join(UUID_R + ".bmp")
	_write_bytes(bmp, _bmp_bytes())
	check(Locator.find_image(_image_sources, UUID_R) == bmp, "bmp is indexable")
	var bmp_result: Dictionary = ImageImport.import_file(_image_dir, UUID_R, bmp)
	check(bmp_result.status == "imported", "bmp image imported")


func test_incremental() -> void:
	_migration = Migration.new()
	_migration.set_logger(RecordingLogger.new())
	root.add_child(_migration)
	_migration.bind(func() -> String: return _audio_dir, func() -> String: return _image_dir)
	_migration.set_scope_provider(func() -> Dictionary: return {"username":"alice", "server":"https://client.invalid"})
	_migration.imported.connect(func(kind: String, ids: Array): _landed[kind].append_array(ids))
	var scan: Dictionary = _migration.set_target(_client)
	check(scan.ok and not _migration.get_state().mismatch, "same account is not flagged")
	check(not bool(scan.get("already_imported", true)), "a new source starts importable")
	check(not bool(scan.get("has_previous_import", true)), "a new source has no completed import")
	var path := _write_audio(UUID_B)
	var before_incremental: Dictionary = _migration.scan()
	check(int(before_incremental.pending_audio_count) == 1, "only uncached audio is pending")
	_migration.request_ids([UUID_B])
	var landed := await _wait_for(func() -> bool: return not _landed.audio.is_empty(), 120)
	check(landed, "incremental import touches only the requested page")
	check(_landed.audio.has(UUID_B) and not _audio_cache.lookup(UUID_B).is_empty(), "incremental audio readable")
	check(FileAccess.file_exists(path), "source file is kept")
	_migration.request_ids([UUID_B])
	await process_frame
	check(_landed.audio.size() == 1, "same id is never queued twice")


func test_bulk() -> void:
	_write_audio(UUID_C)
	_write_png(UUID_C)
	var before_bulk: Dictionary = _migration.scan()
	check(int(before_bulk.pending_audio_count) == 1 and int(before_bulk.pending_image_count) == 1, "bulk pending counts uncached media")
	_migration.request_import()
	var finished := await _wait_for(func() -> bool: return _migration.get_state().mode == "done", 240)
	check(finished, "bulk import finishes")
	_check_bulk_state(_migration.get_state())
	_check_completed_marker()
	await _check_incremental_stops()
	await _check_failed_bulk()
	await _check_source_switch()


func _check_bulk_state(state: Dictionary) -> void:
	check(not state.busy, "bulk import clears its busy flag")
	check(int(state.audio_total) >= 2 and int(state.image_total) >= 1, "bulk import counts both kinds")
	check(int(state.failed) == 0, "bulk import reports no failures for valid sources")


func _check_completed_marker() -> void:
	var marker: Dictionary = Import.read_marker(_audio_dir)
	check(not marker.is_empty() and not str(marker.get("source_hash", "")).is_empty(), "bulk marker records the source")
	var completed: Dictionary = _migration.scan()
	check(bool(completed.has_previous_import) and int(completed.pending_audio_count) == 0 \
		and int(completed.pending_image_count) == 0 and bool(completed.already_imported), "completed bulk scan restores imported state")
	var restored := Migration.new()
	restored.set_logger(RecordingLogger.new())
	root.add_child(restored)
	restored.bind(func() -> String: return _audio_dir, func() -> String: return _image_dir)
	restored.set_scope_provider(func() -> Dictionary: return {"username":"alice", "server":"https://client.invalid"})
	var restored_scan: Dictionary = restored.set_target(_client)
	check(bool(restored_scan.has_previous_import) and int(restored_scan.pending_audio_count) == 0 \
		and bool(restored_scan.already_imported), "a fresh migrator reads the completed marker")
	restored.queue_free()


func _check_incremental_stops() -> void:
	_landed.audio.clear()
	_migration.request_ids([UUID_B])
	await process_frame
	check(_landed.audio.is_empty() and not _migration.is_busy(), "incremental stops scanning once bulk completed")


func _check_failed_bulk() -> void:
	_write_bytes(_audio_sources.path_join(UUID_D + ".wav"), Samples.tone(0.05).slice(0, 200))
	var changed: Dictionary = _migration.scan()
	check(bool(changed.has_previous_import) and int(changed.pending_audio_count) == 1 \
		and not bool(changed.already_imported), "new source media returns to importable")
	_migration.request_import()
	var second_run := await _wait_for(func() -> bool: return _migration.get_state().mode == "done", 240)
	check(second_run and _migration.get_state().failed > 0, "partial bulk import reports its failure")
	var failed: Dictionary = _migration.scan()
	check(bool(failed.has_previous_import) and int(failed.pending_audio_count) == 1 \
		and not bool(failed.already_imported), "failed bulk import does not claim completion")


func _check_source_switch() -> void:
	# 换源后旧标记失效：同一文件在新目录里仍可被按需处理。
	var second := _root.path_join("python2")
	_make_second_client(second)
	var switched: Dictionary = _migration.set_target(second)
	check(switched.ok and not bool(switched.has_previous_import), "second client accepted without the old marker")
	check(_migration.get_state().mismatch, "different account is flagged")
	_migration.request_ids([UUID_B])
	await process_frame
	check(_migration.get_state().mode != "bulk", "source change resets bulk state")


func test_history_image_source() -> void:
	var images = load("res://src/storage/history_images.gd").new(_root.path_join("history-images"), RecordingLogger.new())
	root.add_child(images)
	images.start({"server":"https://client.invalid", "username":"alice", "message_token":"token"})
	images.set_local_source(func() -> String: return _image_sources)
	images.ensure(UUID_A)
	var ready := await _wait_for(func() -> bool: return images.get_state(UUID_A).status == "ready", 60)
	check(ready, "selected python image is used before network")
	if ready:
		check(FileAccess.file_exists(images.get_directory().path_join(UUID_A.sha256_text() + ".image")), "on-demand image copies into account cache")
	var bulk_path := _write_png(UUID_C)
	check(ImageImport.import_file(images.get_directory(), UUID_C, bulk_path).status == "imported", "bulk image written to account cache")
	images.refresh([UUID_C])
	var refreshed := await _wait_for(func() -> bool: return images.get_state(UUID_C).status == "ready", 60)
	check(refreshed, "refresh makes a bulk-imported image visible")
	images.queue_free()
	await process_frame


func test_settings() -> void:
	var store = Store.new(_root.path_join("settings.cfg"))
	check(store.load_settings() != OK, "settings start empty")
	var migration = Migration.new()
	migration.set_logger(RecordingLogger.new())
	root.add_child(migration)
	migration.set_settings(store)
	check(migration.set_target(_client).ok, "target saved through settings")
	var reloaded = Store.new(_root.path_join("settings.cfg"))
	check(reloaded.load_settings() == OK, "settings file written")
	check(str(reloaded.get_value("migration", "python_client_path", "")) == _client, "selected path persisted")
	var restored = Migration.new()
	restored.set_logger(RecordingLogger.new())
	root.add_child(restored)
	restored.set_settings(reloaded)
	var restored_scan: Dictionary = restored.scan()
	check(restored_scan.ok and restored.get_images_directory() == _image_sources, "saved path is revalidated when the page opens")
	restored.queue_free()
	migration.queue_free()
	await process_frame


func _make_second_client(root_path: String) -> void:
	var previous := _client
	_client = root_path
	_audio_sources = _client.path_join("temp/tts_output")
	_image_sources = _client.path_join("temp/images")
	_make_client()
	_write_text(_client.path_join("temp/user.json"), JSON.stringify({
		"username":"bob", "auto_login":false, "server_url":"https://other.invalid",
	}))
	_write_audio(UUID_B)
	_client = previous
	_audio_sources = _client.path_join("temp/tts_output")
	_image_sources = _client.path_join("temp/images")


func test_cache_scope() -> void:
	var digest := Locator.scope_digest("https://client.invalid", "u-1", "luotianyi")
	check(digest == "a1030f03e9e646de10fe76d22781515d9ee897fbe1b6fd765d114fc5cb916953",
		"scope digest matches Python json.dumps byte layout")
	check(Locator.scope_digest("https://client.invalid/", "u-1") == digest,
		"trailing slash is stripped like Python rstrip")


func _make_cache_fixtures() -> void:
	var absolute_root := ProjectSettings.globalize_path(_root)
	_cache_parent = absolute_root.path_join("profile").path_join("AgentLuo").path_join("desktop-cache")
	DirAccess.make_dir_recursive_absolute(_cache_parent)
	_cache_root = _cache_parent.path_join(Locator.scope_digest("https://client.invalid", "u-1", "luotianyi"))
	DirAccess.make_dir_recursive_absolute(_cache_root.path_join("media"))
	_write_cache_media(_cache_root, UUID_E, ".wav", Samples.tone(0.05))
	_write_cache_media(_cache_root, UUID_F, ".m4a", "m4a-marker".to_utf8_buffer())
	_write_cache_media(_cache_root, UUID_G, ".png", _png_bytes())
	_write_cache_media(_cache_root, UUID_H, ".gif", _gif_bytes())
	_write_cache_media(_cache_root, UUID_I, ".bmp", _bmp_bytes())
	_write_cache_media(_cache_root, UUID_J, ".wav", Samples.tone(0.05))
	_write_cache_media(_cache_root, UUID_K, ".wav", Samples.tone(0.05))
	_write_cache_media(_cache_root, UUID_L, ".png", _png_bytes())
	_write_bytes(absolute_root.path_join("escape.png"), _png_bytes())
	var rows := [
		_cache_row(UUID_E, "assistant_tts", "epoch-1", ".wav", 10.0),
		_cache_row(UUID_F, "user_audio", "epoch-1", ".m4a", 9.0),
		_cache_row(UUID_G, "image", "epoch-1", ".png", 8.0),
		_cache_row(UUID_H, "image", "epoch-1", ".gif", 7.0),
		_cache_row(UUID_I, "image", "epoch-1", ".bmp", 6.0),
		_cache_row(UUID_J, "assistant_tts", "epoch-0", ".wav", 5.0),
		_cache_row(UUID_K, "assistant_tts", "epoch-0", ".wav", 4.0),
		_cache_row(UUID_L, "image", "epoch-0", ".png", 3.0),
		{"uuid":UUID_M, "purpose":"image", "epoch":"epoch-1", "path":"../escape.png", "last_used":2.0},
		{"uuid":UUID_S, "purpose":"image", "epoch":"epoch-1", "path":"C:/Windows/win.ini", "last_used":1.0},
		{"uuid":UUID_T, "purpose":"image", "epoch":"epoch-1", "path":"media/../../escape.png", "last_used":0.5},
	]
	var messages := [
		{"uuid":UUID_J, "idx":1, "body":JSON.stringify({"source":"agent"})},
		{"uuid":UUID_K, "idx":2, "body":JSON.stringify({"source":"user"})},
	]
	check(_write_cache_db(_cache_root, "epoch-1", rows, messages), "desktop cache fixture created")
	_wrong_cache = _cache_parent.path_join(Locator.scope_digest("https://client.invalid", "other-user", "luotianyi"))
	DirAccess.make_dir_recursive_absolute(_wrong_cache.path_join("media"))
	_write_cache_media(_wrong_cache, UUID_O, ".wav", Samples.tone(0.05))
	check(_write_cache_db(_wrong_cache, "epoch-1",
		[_cache_row(UUID_O, "assistant_tts", "epoch-1", ".wav", 1.0)], []), "wrong account fixture created")


func test_cache_locator() -> void:
	var session := _cache_session()
	var result := Locator.inspect(_cache_parent, session)
	check(result.ok and result.kind == "cache", "desktop-cache parent resolves to a cache scope")
	check(result.root == _cache_root, "scope digest selects the current account")
	check(str(result.epoch) == "epoch-1" and int(result.latest_index) == 7, "settings epoch and latest index are read")
	check(result.audio_index.has(UUID_E) and result.audio_index.has(UUID_F),
		"python audio index includes wav and m4a")
	check(result.audio_index.has(UUID_J), "assistant tts falls back across epochs for non-user messages")
	check(not result.audio_index.has(UUID_K), "assistant tts never falls back for user messages")
	check(result.image_index.has(UUID_G) and result.image_index.has(UUID_H) and result.image_index.has(UUID_I),
		"python image index includes png, gif and bmp")
	check(not result.image_index.has(UUID_L), "old epoch image is skipped")
	check(not result.image_index.has(UUID_M) and not result.image_index.has(UUID_S) and not result.image_index.has(UUID_T),
		"absolute, parent and dot-dot media paths are rejected")
	check(int(result.stale_epoch_count) >= 1, "stale epoch rows are reported")
	check(int(result.blocked_count) >= 3, "unsafe paths are reported")
	check(not bool(result.cache_scope_mismatch), "matching account digest is not a mismatch")
	var direct := Locator.inspect(_cache_root, session)
	check(direct.ok and direct.root == _cache_root, "digest directory is accepted directly")
	var wrong_session := session.duplicate(true)
	wrong_session.user_id = "other-user"
	var mismatched := Locator.inspect(_cache_root, wrong_session)
	check(mismatched.ok and bool(mismatched.cache_scope_mismatch), "different session digest is flagged")
	check(Locator.find_image(_image_sources, UUID_Q).ends_with(".gif"), "legacy find_image supports gif")
	check(Locator.find_image(_image_sources, UUID_R).ends_with(".bmp"), "legacy find_image supports bmp")


func test_cache_migration() -> void:
	var session := _cache_session()
	_migration.set_scope_provider(func() -> Dictionary: return session)
	var scan: Dictionary = _migration.set_target(_cache_parent)
	check(scan.ok and scan.kind == "cache", "cache target scanned")
	check(int(scan.pending_audio_count) == 2, "two playable wav entries are pending")
	check(int(scan.pending_image_count) == 3, "three images are pending")
	check(int(scan.stale_epoch_count) >= 1, "scan reports stale epochs")
	var db_path := _cache_root.path_join("cache.db")
	var source_wav := _cache_media_path(_cache_root, UUID_E, ".wav")
	var source_gif := _cache_media_path(_cache_root, UUID_H, ".gif")
	var db_hash := _hash_file(db_path)
	var wav_hash := _hash_file(source_wav)
	var gif_hash := _hash_file(source_gif)
	var db_mtime := FileAccess.get_modified_time(db_path)
	_migration.request_import()
	var finished := await _wait_for(func() -> bool: return _migration.get_state().mode == "done", 240)
	check(finished, "cache bulk import finishes")
	var state: Dictionary = _migration.get_state()
	check(int(state.failed) == 0, "cache bulk import reports no failures")
	check(int(state.audio_total) == 2 and int(state.image_total) == 3, "cache bulk import counts playable media")
	check(Import.has_entry(_audio_dir, UUID_E) and Import.has_entry(_audio_dir, UUID_J),
		"current and fallback tts are cached")
	check(not Import.has_entry(_audio_dir, UUID_F), "m4a is indexed but not queued for the WAV cache")
	check(ImageImport.has_entry(_image_dir, UUID_G) and ImageImport.has_entry(_image_dir, UUID_H) \
		and ImageImport.has_entry(_image_dir, UUID_I), "png, gif and bmp images are cached")
	check(not ImageImport.has_entry(_image_dir, UUID_L), "stale epoch image was not imported")
	check(not ImageImport.has_entry(_image_dir, UUID_M), "unsafe path was not imported")
	check(_hash_file(db_path) == db_hash and _hash_file(source_wav) == wav_hash \
		and _hash_file(source_gif) == gif_hash, "source bytes are unchanged")
	check(FileAccess.get_modified_time(db_path) == db_mtime, "source database mtime is unchanged")
	check(FileAccess.file_exists(source_wav) and FileAccess.file_exists(source_gif),
		"source media is copied, not moved")
	var duplicate_audio: Dictionary = Import.import_file(_audio_dir, UUID_E, source_wav)
	check(duplicate_audio.status == "skipped" and duplicate_audio.code == "ALREADY_CACHED",
		"repeated audio import is idempotent")
	var duplicate_image: Dictionary = ImageImport.import_file(_image_dir, UUID_H, source_gif)
	check(duplicate_image.status == "skipped" and duplicate_image.code == "ALREADY_CACHED",
		"repeated image import is idempotent")
	var completed: Dictionary = _migration.scan()
	check(bool(completed.already_imported) and int(completed.pending_audio_count) == 0 \
		and int(completed.pending_image_count) == 0, "completed cache scan stays imported")
	await _check_cache_wrong_account()


func _check_cache_wrong_account() -> void:
	var scan: Dictionary = _migration.set_target(_wrong_cache)
	check(scan.ok and bool(scan.cache_scope_mismatch) and bool(_migration.get_state().mismatch),
		"wrong account cache is flagged")
	check(int(scan.pending_audio_count) == 0 and int(scan.pending_image_count) == 0,
		"wrong account cache is not importable")
	_migration.request_import()
	await process_frame
	var state: Dictionary = _migration.get_state()
	check(state.mode == "unavailable" and str(state.code) == "ACCOUNT_MISMATCH",
		"wrong account import is refused")
	check(int(state.imported) == 0 and not Import.has_entry(_audio_dir, UUID_O),
		"wrong account media is skipped")


func test_wal_cache() -> void:
	var session := _cache_session()
	var digest := Locator.scope_digest(str(session.server), str(session.user_id), str(session.character_id))
	var parent := ProjectSettings.globalize_path(_root).path_join("wal").path_join("desktop-cache")
	_wal_cache = parent.path_join(digest)
	DirAccess.make_dir_recursive_absolute(_wal_cache.path_join("media"))
	_write_cache_media(_wal_cache, UUID_N, ".wav", Samples.tone(0.05))
	var db: Object = ClassDB.instantiate("SQLite")
	check(db != null, "sqlite available for WAL fixture")
	if db == null:
		return
	db.path = _wal_cache.path_join("cache.db")
	db.verbosity_level = 0
	check(db.open_db(), "WAL fixture opens")
	db.query("PRAGMA journal_mode=WAL")
	db.query("PRAGMA wal_autocheckpoint=0")
	db.query("CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
	db.query("CREATE TABLE messages (uuid TEXT PRIMARY KEY, idx INTEGER UNIQUE NOT NULL, body TEXT NOT NULL)")
	db.query("CREATE TABLE coverage (lo INTEGER NOT NULL, hi INTEGER NOT NULL)")
	db.query("CREATE TABLE media (uuid TEXT NOT NULL, purpose TEXT NOT NULL, epoch TEXT NOT NULL, path TEXT NOT NULL, last_used REAL NOT NULL, PRIMARY KEY(uuid, purpose, epoch))")
	db.query_with_bindings("INSERT INTO settings VALUES (?,?)", ["epoch", "wal-epoch"])
	db.query_with_bindings("INSERT INTO media VALUES (?,?,?,?,?)",
		[UUID_N, "assistant_tts", "wal-epoch", "media/" + UUID_N.sha256_text() + ".wav", 1.0])
	_wal_db = db
	check(FileAccess.file_exists(_wal_cache.path_join("cache.db-wal")), "uncheckpointed WAL exists")
	var inspected: Dictionary = Locator.inspect(_wal_cache, session)
	check(inspected.ok and inspected.audio_index.has(UUID_N),
		"WAL-only rows are readable from the copied database")
	var scan: Dictionary = _migration.set_target(_wal_cache)
	check(scan.ok and int(scan.pending_audio_count) == 1, "WAL cache is importable")
	_migration.request_import()
	var finished := await _wait_for(func() -> bool: return _migration.get_state().mode == "done", 120)
	check(finished and Import.has_entry(_audio_dir, UUID_N), "WAL media migrates")
	_wal_db.close_db()
	_wal_db = null


func test_cache_without_epoch() -> void:
	var session := _cache_session()
	var digest := Locator.scope_digest(str(session.server), str(session.user_id), str(session.character_id))
	var root := ProjectSettings.globalize_path(_root).path_join("noepoch").path_join("desktop-cache").path_join(digest)
	DirAccess.make_dir_recursive_absolute(root.path_join("media"))
	_write_cache_media(root, UUID_P, ".png", _png_bytes())
	check(_write_cache_db(root, "", [_cache_row(UUID_P, "image", "epoch-1", ".png", 1.0)], []),
		"epochless fixture created")
	var result := Locator.inspect(root, session)
	check(result.ok and str(result.epoch).is_empty(), "epochless cache is still recognized")
	check(int(result.audio_count) == 0 and int(result.image_count) == 0,
		"missing settings.epoch means no media")


func _write_cache_db(root: String, epoch: String, rows: Array, messages: Array) -> bool:
	DirAccess.make_dir_recursive_absolute(root.path_join("media"))
	var db: Object = ClassDB.instantiate("SQLite")
	if db == null:
		return false
	db.path = root.path_join("cache.db")
	db.verbosity_level = 0
	if not db.open_db():
		return false
	db.query("PRAGMA journal_mode=WAL")
	db.query("CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
	db.query("CREATE TABLE messages (uuid TEXT PRIMARY KEY, idx INTEGER UNIQUE NOT NULL, body TEXT NOT NULL)")
	db.query("CREATE TABLE coverage (lo INTEGER NOT NULL, hi INTEGER NOT NULL)")
	db.query("CREATE TABLE media (uuid TEXT NOT NULL, purpose TEXT NOT NULL, epoch TEXT NOT NULL, path TEXT NOT NULL, last_used REAL NOT NULL, PRIMARY KEY(uuid, purpose, epoch))")
	if not epoch.is_empty():
		db.query_with_bindings("INSERT INTO settings VALUES (?,?)", ["epoch", epoch])
	db.query_with_bindings("INSERT INTO settings VALUES (?,?)", ["latest_index", "7"])
	for row in rows:
		db.query_with_bindings("INSERT INTO media VALUES (?,?,?,?,?)", [
			str(row.uuid), str(row.purpose), str(row.epoch), str(row.path), float(row.last_used),
		])
	for message in messages:
		db.query_with_bindings("INSERT INTO messages VALUES (?,?,?)", [
			str(message.uuid), int(message.idx), str(message.body),
		])
	db.close_db()
	return true


func _cache_session() -> Dictionary:
	return {"server":"https://client.invalid", "username":"alice", "user_id":"u-1", "character_id":"luotianyi"}


func _cache_media_path(root: String, uuid: String, suffix: String) -> String:
	return root.path_join("media").path_join(uuid.sha256_text() + suffix)


func _write_cache_media(root: String, uuid: String, suffix: String, bytes: PackedByteArray) -> void:
	_write_bytes(_cache_media_path(root, uuid, suffix), bytes)


func _cache_row(uuid: String, purpose: String, epoch: String, suffix: String, last_used: float) -> Dictionary:
	return {
		"uuid":uuid, "purpose":purpose, "epoch":epoch,
		"path":"media/" + uuid.sha256_text() + suffix, "last_used":last_used,
	}


func _hash_file(path: String) -> String:
	return FileAccess.get_sha256(path)


func _restore_environment() -> void:
	OS.set_environment("LOCALAPPDATA", _previous_local)


func _wait_for(predicate: Callable, frames: int) -> bool:
	for _index in frames:
		if predicate.call():
			return true
		await process_frame
	return predicate.call()


func _write_audio(id: String) -> String:
	var path := _audio_sources.path_join(id + ".wav")
	_write_bytes(path, Samples.tone(0.05))
	return path


func _write_png(id: String) -> String:
	var path := _image_sources.path_join(id + ".png")
	_write_bytes(path, _png_bytes())
	return path


func _png_bytes() -> PackedByteArray:
	var image := Image.create(2, 2, false, Image.FORMAT_RGBA8)
	image.fill(Color(1, 0, 0, 1))
	return image.save_png_to_buffer()


func _gif_bytes() -> PackedByteArray:
	return "47494638396101000100800000000000ffffff21f90401000000002c00000000010001000002024401003b".hex_decode()


func _bmp_bytes() -> PackedByteArray:
	var bytes := PackedByteArray()
	bytes.resize(58)
	bytes[0] = 0x42
	bytes[1] = 0x4D
	bytes.encode_u32(2, 58)
	bytes.encode_u32(10, 54)
	bytes.encode_u32(14, 40)
	bytes.encode_u32(18, 1)
	bytes.encode_u32(22, 1)
	bytes.encode_u16(26, 1)
	bytes.encode_u16(28, 24)
	bytes.encode_u32(34, 4)
	bytes.encode_u32(38, 2835)
	bytes.encode_u32(42, 2835)
	bytes[56] = 255
	return bytes


func _write_text(path: String, text: String) -> void:
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string(text)
	file.close()


func _write_bytes(path: String, bytes: PackedByteArray) -> void:
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_buffer(bytes)
	file.close()


func remove_folder(path: String) -> void:
	for folder in DirAccess.get_directories_at(path):
		remove_folder(path.path_join(folder))
	for file in DirAccess.get_files_at(path):
		DirAccess.remove_absolute(path.path_join(file))
	DirAccess.remove_absolute(path)
