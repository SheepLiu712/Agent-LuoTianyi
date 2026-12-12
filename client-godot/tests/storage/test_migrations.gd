extends "res://tests/support/test_harness.gd"

const Database = preload("res://src/storage/local_cache_database.gd")
const Scope = preload("res://src/domain/account_scope.gd")
const Migration = preload("res://src/storage/python_media_migration.gd")
const Policy = preload("res://src/storage/cache_policy.gd")
const ID := "503f9683-08b7-4359-8743-b1dc098729fe"
const FOREIGN := "f1000000-1111-4321-abcd-222233334444"
const AGENT := "fa000000-1111-4321-abcd-222233334444"
const SESSION := {"server": "https://example.test", "user_id": "first", "username": "same"}
## Python 端使用 json.dumps(scope, sort_keys=True) 生成目录摘要。
const DIGEST := "2e9377226addf31125685d59236b33370858fd8d59d7386e2c2afaf94e7696b3"


func _run_all() -> void:
	var base := _temp_dir("desktop-transition")
	_check_scope(base)
	_check_unsupported(base)
	var history := _seed_history(base)
	await _check_import(base)
	await _check_legacy(base, history)
	history.close()
	_remove_tree(base)


func _check_scope(base: String) -> void:
	var db := Database.new()
	var key := Scope.cache_key(SESSION)
	_check(db.open(base, key).ok, "open the first account")
	var saved := db.execute("save_local", {"scope": key, "message": {
		"id": "pending", "role": "user", "type": "text", "text": "private", "timestamp": 1700000000,
		"status": "pending"}, "entry": {"event": "send"}})
	_check(saved.ok, "queue message before logout")
	db.close()
	for change: Dictionary in [{"user_id": "second"}, {"server": "https://two.test"}, {"character_id": "other"}]:
		var other := Scope.cache_key(SESSION.merged(change, true))
		_check(db.open(base, other).ok, "new account or character opens independently")
		_eq(db.execute("read_latest", {"scope": other}).data.messages, [], "no other account's pending text")
		db.close()
	_check(db.open(base, key).ok, "original account can reopen")
	_eq(db.execute("read_latest", {"scope": key}).data.messages.size(), 1, "original pending message remains")
	_check_rebuild(db, base, key)
	db.close()


func _check_rebuild(database: Database, root: String, scope: String) -> void:
	var rebuilt: Dictionary = database.execute("reset_scope", {"scope": scope})
	_check(rebuilt.get("ok", false), "explicit reset rebuilds cache")
	var recovery: Dictionary = rebuilt.get("data", {}).get("recovery", {})
	_eq(recovery.get("outcome", ""), "rebuilt", "rebuild outcome")
	_eq(recovery.get("archived", false), true, "original database archived")
	var backup: String = root.path_join(scope).path_join(str(recovery.get("backup_id", "")))
	_check(FileAccess.file_exists(backup.path_join("metadata.json")), "recovery metadata persisted")
	_eq(Database.consume_last_recovery_notice(scope), recovery, "rebuild notice matches return value")
	_eq(Database.consume_last_recovery_notice(scope), {}, "notice consumed once")
	_eq(database.execute("read_latest", {"scope": scope}).get("data", {}).get("messages", [1]), [],
		"rebuilt database is empty")


func _check_unsupported(base: String) -> void:
	var scope := "f".repeat(64)
	var folder := base.path_join(scope)
	_eq(DirAccess.make_dir_recursive_absolute(folder), OK, "prepare unknown database")
	var path := folder.path_join("history.db")
	var sqlite: Object = ClassDB.instantiate("SQLite")
	sqlite.path = path
	sqlite.verbosity_level = 0
	_check(sqlite.open_db(), "open sample")
	_check(sqlite.query("PRAGMA application_id=1280591961"), "mark application")
	_check(sqlite.query("PRAGMA user_version=101"), "mark unsupported format")
	_check(sqlite.close_db(), "close sample")
	var before := FileAccess.get_sha256(path)
	var db := Database.new()
	for attempt in range(2):
		_eq(db.open(base, scope).code, "CACHE_VERSION_UNSUPPORTED", "do not migrate unsupported files")
		db.close()
		_eq(FileAccess.get_sha256(path), before, "unsupported file remains unchanged")


func _seed_history(base: String) -> Database:
	var db := Database.new()
	var scope := Scope.cache_key(SESSION)
	_check(db.open(base.path_join("history"), scope).ok, "open live chat history")
	var state := {"user_id": SESSION.user_id, "character_id": "luotianyi", "history_epoch": "current", "latest_index": 2}
	_check(db.execute("apply_history_state", {"scope": scope, "state": state}).ok, "accept online summary")
	var image := {"uuid": ID, "index": 1, "source": "user", "type": "image", "timestamp": 1700000000,
		"content": "", "media": [{"purpose": "image", "available": false}]}
	var reply := {"uuid": AGENT, "index": 2, "source": "agent", "type": "text", "timestamp": 1700000001,
		"content": "reply", "media": []}
	for item: Dictionary in [image, reply]:
		_check(db.execute("apply_committed", {
			"scope": scope, "item": item, "history_epoch": "current",
		}).ok, "confirmed history for media validation")
	return db


func _session(base: String) -> Dictionary:
	return SESSION.merged({"history_root": base.path_join("history"), "history_epoch": "current"})


func _check_legacy(base: String, history: Database) -> void:
	var source := base.path_join("legacy")
	var images := source.path_join("temp/images")
	var audio := source.path_join("temp/tts_output")
	for directory: String in [images, audio, source.path_join("config")]:
		_eq(DirAccess.make_dir_recursive_absolute(directory), OK, "create legacy directory")
	_write_text(source.path_join("config/config.json"), '{"live2d":{"model":{"model_path":"model.json"}}}')
	_write_text(source.path_join("model.json"), "{}")
	for id: String in [ID, FOREIGN, AGENT]:
		_eq(Image.create(8, 8, false, Image.FORMAT_RGB8).save_png(images.path_join(id + ".png")), OK, "mixed PNG")
		var stream := FileAccess.open(audio.path_join(id + ".wav"), FileAccess.WRITE)
		var wav := "52494646247d000057415645666d74201000000001000100803e0000007d00000200100064617461007d0000".hex_decode()
		wav.resize(32044)
		stream.store_buffer(wav)
		stream.close()
	var target := base.path_join("legacy-images").path_join(Scope.cache_key(SESSION))
	var tts := base.path_join("audio").path_join(Scope.cache_key(SESSION))
	_eq(DirAccess.make_dir_recursive_absolute(tts), OK, "open local audio directory")
	var migration := Migration.new()
	root.add_child(migration)
	migration.bind(func(): return tts, func(): return target)
	migration.set_scope_provider(func(): return _session(base))
	var scan := migration.set_target(source)
	_eq(scan.get("pending_audio_count"), 1, "only confirmed agent speech")
	_eq(scan.get("pending_image_count"), 1, "only confirmed image")
	_eq(scan.get("unverified_count"), 4, "skip foreign and wrong-purpose files before confirmation")
	await _run_import(migration)
	_eq(migration.get_state().imported, 2, "verified speech and image copied")
	_eq(migration.get_state().skipped, 4, "unverified files included in result")
	_check(FileAccess.file_exists(tts.path_join(AGENT.sha256_text() + ".audio")), "agent speech retained")
	_check(not FileAccess.file_exists(tts.path_join(ID.sha256_text() + ".audio")), "no TTS on user message")
	_check(not FileAccess.file_exists(target.path_join(FOREIGN.sha256_text() + ".image")), "foreign image skipped")
	_check(FileAccess.file_exists(images.path_join(FOREIGN + ".png")), "foreign original left intact")
	migration.scan()
	_check(history.execute("clear_history", {"scope": Scope.cache_key(SESSION)}).ok, "history cleared after scan")
	await _run_import(migration)
	_eq(migration.get_state().scan.unverified_count, 6, "recheck membership at confirmation")
	migration.stop()
	migration.queue_free()


func _run_import(migration: Migration) -> void:
	migration.request_import()
	for frame in range(120):
		if not migration.is_busy():
			break
		await process_frame


func _check_import(base: String) -> void:
	var source := base.path_join("desktop-cache").path_join(DIGEST)
	var target := base.path_join("images").path_join(Scope.cache_key(SESSION))
	var media := source.path_join("media")
	_eq(DirAccess.make_dir_recursive_absolute(media), OK, "prepare Python media")
	_eq(Image.create(8, 8, false, Image.FORMAT_RGB8).save_png(media.path_join("test.bin")), OK, "PNG with bin suffix")
	var path := source.path_join("cache.db")
	_seed_cache(path)
	var before := FileAccess.get_sha256(path)
	var migration := Migration.new()
	root.add_child(migration)
	migration.bind(func(): return "", func(): return target)
	migration.set_scope_provider(func(): return SESSION.merged({"user_id": "other"}, true))
	_eq(migration.set_target(source).code, "ACCOUNT_MISMATCH", "another account cannot import")
	migration.set_scope_provider(func(): return SESSION)
	_eq(migration.set_target(source).get("pending_image_count"), 0, "no import before history is verified")
	migration.set_scope_provider(func(): return _session(base))
	var scan := migration.set_target(source)
	_eq(scan.get("pending_image_count", 0), 1, "current epoch Python image discovered")
	_eq(Policy.scan_images(target).size(), 0, "selecting the directory does not import")
	await _run_import(migration)
	_eq(migration.get_state().skipped, 1, "correct source digest does not prove message ownership")
	_eq(migration.get_state().imported, 1, "manual import completes")
	_eq(Policy.scan_images(target).size(), 1, "only matching media copied")
	_eq(FileAccess.get_sha256(path), before, "source database unchanged")
	_eq(FileAccess.get_sha256(target.path_join(ID.sha256_text()+".image")),
		FileAccess.get_sha256(media.path_join("test.bin")), "source image retained and copied intact")
	var images := preload("res://src/storage/history_image_cache.gd").new(base.path_join("images"), null)
	root.add_child(images)
	images.start(SESSION.merged({"message_token": "test"}))
	_check(images.preview(ID) != null, "imported image can be viewed offline")
	var marker := target.path_join(ID.sha256_text() + ".image.used")
	_check(FileAccess.file_exists(marker), "preview records access for eviction")
	_eq(Policy.scan_images(target)[0].last_used, FileAccess.get_modified_time(marker), "scan uses preview time")
	_eq(Policy.remove_entry(Policy.scan_images(target)[0]), OK, "remove viewed image")
	_check(not FileAccess.file_exists(marker), "cleanup removes access metadata")
	var bytes := FileAccess.get_file_as_bytes(media.path_join("test.bin"))
	var encoded := Marshalls.raw_to_base64(bytes)
	_eq(images.store_local(ID, bytes), OK, "save local image with loaded thumbnail")
	_eq(Policy.remove_entry(Policy.scan_images(target)[0]), OK, "evict pending media")
	_check(images.preview_visual(ID, encoded) != null, "open full pending image immediately after cleanup")
	images.stop()
	images.start(SESSION.merged({"message_token": "test"}))
	images.ensure_local(ID, encoded)
	_check(images.preview(ID) != null, "pending attachment remains viewable after cleanup and restart")
	images.free()
	migration.stop()
	_eq(migration.get_target_path(), "", "logout forgets the source")
	migration.queue_free()


func _seed_cache(path: String) -> void:
	var sqlite: Object = ClassDB.instantiate("SQLite")
	sqlite.path = path
	sqlite.verbosity_level = 0
	_check(sqlite.open_db(), "open Python cache")
	_check(sqlite.query("CREATE TABLE settings(key TEXT PRIMARY KEY,value TEXT NOT NULL)"), "settings")
	_check(sqlite.query("INSERT INTO settings VALUES('epoch','current')"), "current history")
	_check(sqlite.query("CREATE TABLE media(uuid TEXT,purpose TEXT,epoch TEXT,path TEXT,last_used REAL)"), "media")
	_check(sqlite.query_with_bindings("INSERT INTO media VALUES(?,'image','current','media/test.bin',1)", [ID]),
		"current image")
	_check(sqlite.query("INSERT INTO media VALUES('503f9683-08b7-4359-8743-b1dc098729ff','image','old','media/test.bin',1)"),
		"obsolete image")
	_check(sqlite.query_with_bindings("INSERT INTO media VALUES(?,'image','current','media/test.bin',1)", [FOREIGN]),
		"foreign UUID in correct Python account directory")
	_check(sqlite.close_db(), "close Python cache")
