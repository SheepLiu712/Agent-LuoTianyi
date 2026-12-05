extends RefCounted
## 账号作用域内的本地缓存库仓储：连接生命周期 + 命令白名单 + 硬重置。
## 对外入口为 `open(root, scope)`、`execute(operation, payload)`、`metadata()`、`reset()`；
## 连接、建库、文件头检测、命令分发全部收在这里，不向上层泄漏 SQLite 细节。
## 除 `open_scope` 外，所有命令都必须核对 scope，防止旧账号的请求写进新账号。

const SQLiteWorker = preload("res://src/storage/sqlite_worker.gd")
const Schema = preload("res://src/storage/local_database_schema.gd")
const Access = preload("res://src/storage/sqlite_statement_executor.gd")
const Reader = preload("res://src/storage/timeline_reader.gd")
const LocalMessageStore = preload("res://src/storage/local_message_store.gd")
const PageStore = preload("res://src/storage/history_page_store.gd")
const Installer = preload("res://src/storage/local_database_installer.gd")
const DynamicsStore = preload("res://src/storage/dynamics_store.gd")
const CoverageStore = preload("res://src/storage/history_coverage_store.gd")
const MediaMigration = preload("res://src/storage/history_media_migrator.gd")
const V2Migration = preload("res://src/storage/history_v2_migrator.gd")
const ReceiptMigration = preload("res://src/storage/history_receipt_migrator.gd")
const MessageTime = preload("res://src/domain/message_time.gd")
const CachePolicy = preload("res://src/storage/cache_policy.gd")

## 文件头偏移：SQLite 头固定 100 字节，user_version@60、application_id@68。
const HEADER_SIZE := 100
const USER_VERSION_OFFSET := 60
const APPLICATION_ID_OFFSET := 68
const CACHE_FILES: Array[String] = ["history.db-wal", "history.db-shm", "history.db"]
const WAITING_HISTORY_TTL_MS := 24 * 60 * 60 * 1000
const OUTCOME_REBUILT := "rebuilt"
const OUTCOME_REBUILD_FAILED := "rebuild_failed"
const OUTCOME_ORIGINAL_PRESERVED := "original_preserved"

static var _notice_lock := Mutex.new()
static var _notices: Dictionary[String, Dictionary] = {}

# 原因：SQLite 是 ClassDB 动态注册的插件类型，无法在解析期声明具体脚本类型。
var _db: Object
var _access: Access
var _reader: Reader
var _local_store: LocalMessageStore
var _page_store: PageStore
var _dynamics: DynamicsStore
var _coverage: CoverageStore
var _scope := ""
var _path := ""
var _handlers: Dictionary = {}


func _init() -> void:
	_configure_handlers()


func open(root_path: String, scope: String) -> Dictionary:
	if close() != OK:
		return _failure("CACHE_CLOSE_FAILED")
	var candidate_path := root_path.path_join(scope).path_join("history.db")
	var preflight := _preflight(root_path, scope)
	if not preflight.get("ok", false):
		return _open_preserved(preflight, candidate_path, scope)
	var state: Dictionary = preflight.get("data", {})
	var path: String = state.get("path", "")
	var kind: String = state.get("state", "")
	var is_new := kind == "new"
	var files: Array[String] = state.get("files", [])
	if is_new and not files.is_empty():
		return _rebuild_cache(path, scope, "ORPHAN_SIDECARS", state)
	var opened := _open_connection(path, scope)
	if not opened.get("ok", false):
		return _open_failure(opened, path, scope, is_new)
	if not is_new:
		var identity_failure := _identity_failure(state, scope)
		if not identity_failure.is_empty():
			return identity_failure
	if kind == "incompatible":
		return _rebuild_cache(path, scope, "CACHE_VERSION_UNSUPPORTED", state)
	var prepared := _prepare(is_new)
	if not prepared.get("ok", false):
		return _prepare_failure(prepared, kind, is_new, path, scope, state)
	return prepared


func _open_preserved(
	preflight: Dictionary, candidate_path: String, scope: String
) -> Dictionary:
	if preflight.get("data", {}).get("state", "") == "preserved":
		_path = candidate_path
		_scope = scope
		return _finish_recovery(scope, OUTCOME_ORIGINAL_PRESERVED, preflight)
	return preflight


func _open_failure(
	opened: Dictionary, path: String, scope: String, is_new: bool
) -> Dictionary:
	_path = path
	_scope = scope
	return opened if is_new else _finish_recovery(scope, OUTCOME_ORIGINAL_PRESERVED, opened)


func _identity_failure(state: Dictionary, scope: String) -> Dictionary:
	var identity := _database_identity(_access)
	var actual: Dictionary = identity.get("data", {})
	if bool(identity.get("ok", false)) and _same_identity(state, actual):
		return {}
	var failure := _preserved("CACHE_ACTIVE_FILES_CHANGED", actual)
	if _disconnect_database() != OK:
		failure["recovery_detail"] = "CACHE_CLOSE_FAILED"
	return _finish_recovery(scope, OUTCOME_ORIGINAL_PRESERVED, failure)


func _prepare_failure(
	prepared: Dictionary,
	kind: String,
	is_new: bool,
	path: String,
	scope: String,
	state: Dictionary
) -> Dictionary:
	var code: String = prepared.get("code", "")
	var rebuild_reasons := ["CACHE_AUTO_VACUUM_INCOMPATIBLE", "CACHE_SCHEMA_INVALID", "CACHE_INTEGRITY_FAILED"]
	if kind == "current" and code in rebuild_reasons:
		return _rebuild_cache(path, scope, code, state)
	if _disconnect_database() != OK:
		prepared["recovery_detail"] = "CACHE_CLOSE_FAILED"
	if not is_new:
		return _finish_recovery(scope, OUTCOME_ORIGINAL_PRESERVED, prepared)
	prepared["detail"] = code
	return prepared


func close() -> Error:
	if _db != null:
		_access.execute(Schema.WAL_CHECKPOINT)
		_access.execute(Schema.OPTIMIZE)
		return _disconnect_database()
	_path = ""
	_scope = ""
	return OK


func _disconnect_database() -> Error:
	if not _db.close_db():
		return ERR_CANT_OPEN
	_db = null
	_access = null
	_reader = null
	_local_store = null
	_page_store = null
	_dynamics = null
	_coverage = null
	_scope = ""
	_path = ""
	return OK


func metadata() -> Dictionary:
	if _coverage == null:
		return _failure("CACHE_CONNECTION_INVALID")
	return _coverage.read_metadata()


func execute(operation: String, payload: Dictionary) -> Dictionary:
	if not _handlers.has(operation):
		return _failure("UNKNOWN_STORAGE_OPERATION")
	var handler: Callable = _handlers[operation]
	return handler.call(payload)


func reset() -> Dictionary:
	var data: Dictionary
	if _access != null:
		var identity := _database_identity(_access)
		if not identity.get("ok", false):
			return _finish_recovery(_scope, OUTCOME_ORIGINAL_PRESERVED, identity)
		data = identity.get("data", {})
	else:
		if _path.is_empty():
			return _failure("CACHE_CONNECTION_INVALID")
		var header := _read_header(_path)
		if not header.get("ok", false):
			return _finish_recovery(_scope, OUTCOME_ORIGINAL_PRESERVED, header)
		data = header.get("data", {})
	var listed := _list_cache_files(_path.get_base_dir())
	var files: Array[String] = []
	if listed.get("ok", false):
		files.assign(listed.get("data", {}).get("files", []))
	var classified := _classify_existing(_path, data, files)
	if not classified.get("ok", false):
		return _finish_recovery(_scope, OUTCOME_ORIGINAL_PRESERVED, classified)
	return _rebuild_cache(_path, _scope, "USER_RESET", data)


func _configure_handlers() -> void:
	_handlers = {
		SQLiteWorker.OP_OPEN_SCOPE: _open_command,
		SQLiteWorker.OP_READ_LATEST: _read_latest_command,
		SQLiteWorker.OP_READ_BEFORE: _read_before_command,
		SQLiteWorker.OP_SAVE_PAGE: _save_page_command,
		SQLiteWorker.OP_APPLY_HISTORY_STATE: _apply_history_state_command,
		SQLiteWorker.OP_APPLY_COMMITTED: _apply_committed_command,
		SQLiteWorker.OP_SAVE_LOCAL: _save_local_command,
		SQLiteWorker.OP_UPDATE_LOCAL: _update_local_command,
		SQLiteWorker.OP_DELETE_LOCAL: _delete_local_command,
		SQLiteWorker.OP_READ_SYNC_STATE: _read_sync_command,
		SQLiteWorker.OP_FLUSH: _flush_command,
		SQLiteWorker.OP_CLOSE_SCOPE: _close_command,
		SQLiteWorker.OP_RESET_SCOPE: _reset_command,
		SQLiteWorker.OP_DYNAMICS_LOAD: _dynamics_load_command,
		SQLiteWorker.OP_DYNAMICS_SAVE_POSTS: _dynamics_save_posts_command,
		SQLiteWorker.OP_DYNAMICS_SAVE_COMMENTS: _dynamics_save_comments_command,
		SQLiteWorker.OP_DYNAMICS_MARK_READ: _dynamics_mark_read_command,
		SQLiteWorker.OP_DYNAMICS_STATE: _dynamics_state_command,
	}


func _open_command(payload: Dictionary) -> Dictionary:
	return open(str(payload.get("root", "")), str(payload.get("scope", "")))


func _read_latest_command(payload: Dictionary) -> Dictionary:
	var guard := _guard(payload)
	if not guard.ok:
		return guard
	return _reader.latest(int(payload.get("limit", Reader.DEFAULT_LIMIT)))


func _read_before_command(payload: Dictionary) -> Dictionary:
	var guard := _guard(payload)
	if not guard.ok:
		return guard
	return _reader.before(
		str(payload.get("anchor_id", "")),
		int(payload.get("limit", Reader.DEFAULT_LIMIT))
	)


func _save_page_command(payload: Dictionary) -> Dictionary:
	var guard := _guard(payload)
	if not guard.ok:
		return guard
	var page: Dictionary = payload.get("page", {})
	var context: Dictionary = payload.get("context", {})
	return _access.transaction(
		func() -> Dictionary: return _page_store.save(page, context), "save_page"
	)


func _apply_history_state_command(payload: Dictionary) -> Dictionary:
	var guard := _guard(payload)
	if not guard.ok:
		return guard
	var state: Dictionary = payload.get("state", {})
	return _access.transaction(
		func() -> Dictionary: return _coverage.apply_state(state), "apply_history_state"
	)


func _apply_committed_command(payload: Dictionary) -> Dictionary:
	var guard := _guard(payload)
	if not guard.ok:
		return guard
	var item: Dictionary = payload.get("item", {})
	var epoch := str(payload.get("history_epoch", ""))
	return _access.transaction(
		func() -> Dictionary: return _page_store.apply_committed(item, epoch),
		"apply_committed"
	)


func _save_local_command(payload: Dictionary) -> Dictionary:
	var guard := _guard(payload)
	if not guard.ok:
		return guard
	var message: Dictionary = payload.get("message", {})
	var entry: Dictionary = payload.get("entry", {})
	return _access.transaction(
		func() -> Dictionary: return _local_store.save_local(message, entry), "save_local"
	)


func _update_local_command(payload: Dictionary) -> Dictionary:
	var guard := _guard(payload)
	if not guard.ok:
		return guard
	var message_id := str(payload.get("message_id", ""))
	var patch: Dictionary = payload.get("patch", {})
	return _access.transaction(
		func() -> Dictionary: return _local_store.update_local(message_id, patch),
		"update_local"
	)


func _delete_local_command(payload: Dictionary) -> Dictionary:
	var guard := _guard(payload)
	if not guard.ok:
		return guard
	return _local_store.delete_local(str(payload.get("message_id", "")))


func _read_sync_command(payload: Dictionary) -> Dictionary:
	var guard := _guard(payload)
	if not guard.ok:
		return guard
	return metadata()


func _flush_command(payload: Dictionary) -> Dictionary:
	var guard := _guard(payload)
	if not guard.ok:
		return guard
	var checkpoint: Dictionary = _access.execute(Schema.WAL_CHECKPOINT)
	if not checkpoint.ok:
		return checkpoint
	return _access.execute(Schema.OPTIMIZE)


func _close_command(payload: Dictionary) -> Dictionary:
	var guard := _guard(payload)
	if not guard.ok:
		return guard
	return _success() if close() == OK else _failure("CACHE_CLOSE_FAILED")


func _reset_command(payload: Dictionary) -> Dictionary:
	var guard := _guard(payload)
	if not guard.ok:
		return guard
	return reset()


func _dynamics_load_command(payload: Dictionary) -> Dictionary:
	var guard := _guard(payload)
	if not guard.ok:
		return guard
	return _dynamics.load(payload)


func _dynamics_save_posts_command(payload: Dictionary) -> Dictionary:
	var guard := _guard(payload)
	if not guard.ok:
		return guard
	return _dynamics.save_posts(payload)


func _dynamics_save_comments_command(payload: Dictionary) -> Dictionary:
	var guard := _guard(payload)
	if not guard.ok:
		return guard
	return _dynamics.save_comments(payload)


func _dynamics_mark_read_command(payload: Dictionary) -> Dictionary:
	var guard := _guard(payload)
	if not guard.ok:
		return guard
	return _dynamics.mark_read(payload)


func _dynamics_state_command(payload: Dictionary) -> Dictionary:
	var guard := _guard(payload)
	if not guard.ok:
		return guard
	return _dynamics.state(payload)


func _guard(payload: Dictionary) -> Dictionary:
	return _success() if str(payload.get("scope", "")) == _scope else _failure("STALE_SCOPE")


func _preflight(root_path: String, scope: String) -> Dictionary:
	if not _valid_scope(scope):
		return _failure("INVALID_INPUT")
	if not ClassDB.class_exists("SQLite"):
		return _failure("STORAGE_UNAVAILABLE")
	var directory := root_path.path_join(scope)
	if DirAccess.make_dir_recursive_absolute(directory) != OK:
		return _preserved("CACHE_IO_ERROR")
	var listed := _list_cache_files(directory)
	if not listed.get("ok", false):
		return listed
	var files: Array[String] = listed.get("data", {}).get("files", [])
	var path := directory.path_join("history.db")
	if not files.has("history.db"):
		return _success({"state": "new", "path": path, "files": files})
	var header := _read_header(path)
	if not header.get("ok", false):
		return header
	var state: Dictionary = header.get("data", {})
	if files.has("history.db-wal"):
		var wal_size := CachePolicy.readable_file_size(path + "-wal")
		if wal_size < 0:
			return _preserved("CACHE_IO_ERROR", state)
		if wal_size > 0:
			var effective := CachePolicy.query_database_copy(path, true, directory, _database_identity)
			if not effective.get("ok", false):
				return _preserved(str(effective.get("code", "CACHE_IO_ERROR")), state)
			state = effective.get("data", {})
	return _classify_existing(path, state, files)


func _classify_existing(path: String, state: Dictionary, files: Array[String]) -> Dictionary:
	if int(state.get("application_id", -1)) != Schema.APPLICATION_ID:
		return _preserved("CACHE_APPLICATION_UNKNOWN", state)
	var version := int(state.get("db_version", -1))
	if version > Schema.VERSION:
		return _preserved("CACHE_FUTURE_VERSION", state)
	if version < 0:
		return _preserved("CACHE_IO_ERROR", state)
	var kind := "current" if version == Schema.VERSION else "migratable"
	if version < Schema.VERSION_V100:
		kind = "incompatible"
	return _success(state.merged({"state": kind, "path": path, "files": files}))


func _list_cache_files(directory: String) -> Dictionary:
	var access := CachePolicy.open_safe_history_directory(directory)
	if access == null:
		return _preserved("CACHE_IO_ERROR")
	access.include_hidden = true
	if access.list_dir_begin() != OK:
		return _preserved("CACHE_IO_ERROR")
	var files: Array[String] = []
	var name := access.get_next()
	while not name.is_empty():
		var cache_name := name.to_lower() if OS.get_name() == "Windows" else name
		if cache_name in CACHE_FILES:
			if access.current_is_dir() or access.is_link(name):
				return _preserved("CACHE_IO_ERROR")
			files.append(cache_name)
		name = access.get_next()
	access.list_dir_end()
	return _success({"files": files})


func _read_header(path: String) -> Dictionary:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return _preserved("CACHE_IO_ERROR")
	var bytes := file.get_buffer(HEADER_SIZE)
	var error := file.get_error()
	file.close()
	if bytes.size() != HEADER_SIZE or error != OK:
		return _preserved("CACHE_IO_ERROR")
	if bytes.slice(0, 15).get_string_from_ascii() != "SQLite format 3" or bytes[15] != 0:
		return _preserved("CACHE_NOT_SQLITE")
	return _success({
		"db_version": _big_endian_32(bytes, USER_VERSION_OFFSET),
		"application_id": _big_endian_32(bytes, APPLICATION_ID_OFFSET),
	})


func _open_connection(path: String, scope: String) -> Dictionary:
	var db: Object = ClassDB.instantiate("SQLite")
	if db == null:
		return _failure("STORAGE_UNAVAILABLE")
	db.path = path
	db.verbosity_level = 0
	if not db.open_db():
		db.close_db()
		return _failure("CACHE_OPEN_FAILED")
	_attach(db, path, scope)
	return _success()


func _attach(db: Object, path: String, scope: String) -> void:
	_db = db
	_path = path
	_scope = scope
	_access = Access.new(db)
	_reader = Reader.new(_access)
	_local_store = LocalMessageStore.new(_access)
	_page_store = PageStore.new(_access, _local_store)
	_dynamics = DynamicsStore.new(_access)
	_coverage = CoverageStore.new(_access)


func _prepare(is_new: bool) -> Dictionary:
	var configured := _configure()
	if not configured.get("ok", false):
		return configured
	var schema := _install() if is_new else _ensure_schema()
	if not schema.get("ok", false):
		return schema
	var recovered := _recover_delivery()
	if not recovered.get("ok", false):
		return recovered
	return metadata()


func _configure() -> Dictionary:
	for pragma in Schema.PRAGMAS:
		var result: Dictionary = _access.execute(pragma)
		if not result.ok:
			return result
	return _verify_pragmas()


func _verify_pragmas() -> Dictionary:
	var auto_vacuum: Dictionary = _access.query(Schema.READ_AUTO_VACUUM)
	if not auto_vacuum.ok:
		return auto_vacuum
	var vacuum: int = _access.get_first_row(auto_vacuum).get("auto_vacuum", -1)
	if vacuum != 2:
		return _failure("CACHE_AUTO_VACUUM_INCOMPATIBLE" if vacuum in [0, 1] else "CACHE_CONFIG_FAILED")
	var application: Dictionary = _access.query(Schema.READ_APPLICATION_ID)
	if not application.ok:
		return application
	if int(_access.get_first_row(application).get("application_id", -1)) != Schema.APPLICATION_ID:
		return _failure("CACHE_CONFIG_FAILED")
	var journal: Dictionary = _access.query(Schema.READ_JOURNAL_MODE)
	if not journal.ok:
		return journal
	if str(_access.get_first_row(journal).get("journal_mode", "")).to_lower() != "wal":
		return _failure("CACHE_CONFIG_FAILED")
	var foreign: Dictionary = _access.query(Schema.READ_FOREIGN_KEYS)
	if not foreign.ok:
		return foreign
	if int(_access.get_first_row(foreign).get("foreign_keys", -1)) != 1:
		return _failure("CACHE_CONFIG_FAILED")
	return _success()


func _ensure_schema() -> Dictionary:
	var version := _version(_access)
	if not version.get("ok", false):
		return version
	var value: int = version.get("data", {}).get("db_version", -1)
	if value == Schema.VERSION:
		return _validate()
	if value == Schema.VERSION_V100:
		var media: Dictionary = MediaMigration.migrate(_access)
		if not media.ok:
			return media
		return _upgrade_v2()
	if value == Schema.VERSION_V101:
		return _upgrade_v2()
	if value == Schema.VERSION_V102:
		return _upgrade_receipts()
	return _failure("CACHE_FUTURE_VERSION" if value > Schema.VERSION else "CACHE_VERSION_UNSUPPORTED")


## v101 -> v102 -> v103 必须连续执行，否则中间版本永远写不出来。
func _upgrade_v2() -> Dictionary:
	var migrated: Dictionary = V2Migration.migrate(_access)
	if not migrated.ok:
		return migrated
	return _upgrade_receipts()


func _upgrade_receipts() -> Dictionary:
	var migrated: Dictionary = ReceiptMigration.migrate(_access)
	if not migrated.ok:
		return migrated
	return _validate()


func _version(access: Access) -> Dictionary:
	var result := access.query(Schema.READ_VERSION)
	if not result.get("ok", false):
		return _failure("CACHE_IO_ERROR")
	var version: int = access.get_first_row(result).get("user_version", -1)
	return _failure("CACHE_IO_ERROR") if version < 0 else _success({"db_version": version})


func _database_identity(access: Access) -> Dictionary:
	var result := _version(access)
	if not result.get("ok", false):
		return result
	var application := access.query(Schema.READ_APPLICATION_ID)
	if not application.get("ok", false):
		return _failure("CACHE_IO_ERROR")
	var application_id: int = access.get_first_row(application).get("application_id", -1)
	if application_id < 0:
		return _failure("CACHE_IO_ERROR")
	var data: Dictionary = result.get("data", {})
	data["application_id"] = application_id
	return result


static func _same_identity(first: Dictionary, second: Dictionary) -> bool:
	return (
		first.get("application_id", -1) == second.get("application_id", -2)
		and first.get("db_version", -1) == second.get("db_version", -2)
	)


func _install() -> Dictionary:
	return _access.transaction(_install_in_transaction, "install_schema")


func _install_in_transaction() -> Dictionary:
	var installed := Installer.install(_access, _scope, Schema.VERSION)
	if not installed.ok:
		return installed
	return _validate()


func _rebuild_cache(path: String, scope: String, reason: String, identity: Dictionary) -> Dictionary:
	if _db != null:
		var checkpoint := _checkpoint_for_recovery()
		if not checkpoint.get("ok", false):
			return _finish_recovery(scope, OUTCOME_ORIGINAL_PRESERVED, checkpoint)
		if _disconnect_database() != OK:
			return _finish_recovery(scope, OUTCOME_ORIGINAL_PRESERVED, _failure("CACHE_CLOSE_FAILED"))
	var directory := path.get_base_dir()
	var archive := _archive(directory, scope, reason, identity)
	if not archive.get("ok", false):
		return _finish_recovery(scope, OUTCOME_ORIGINAL_PRESERVED, archive)
	var backup: Dictionary = archive.get("data", {})
	var retired := _retire_active_files(directory, backup)
	if not retired.get("ok", false):
		return _finish_recovery(scope, OUTCOME_ORIGINAL_PRESERVED, retired, backup)
	var result := _open_connection(path, scope)
	if result.get("ok", false):
		result = _prepare(true)
		if not result.get("ok", false) and _disconnect_database() != OK:
			result["recovery_detail"] = "CACHE_CLOSE_FAILED"
	var outcome := OUTCOME_REBUILT if result.get("ok", false) else OUTCOME_REBUILD_FAILED
	return _finish_recovery(scope, outcome, result, backup)


func _checkpoint_for_recovery() -> Dictionary:
	var checkpoint := _access.query(Schema.WAL_CHECKPOINT)
	if not checkpoint.get("ok", false):
		return _failure("CACHE_CHECKPOINT_FAILED")
	var row := _access.get_first_row(checkpoint)
	var busy: int = row.get("busy", -1)
	if busy > 0:
		return _failure("CACHE_CHECKPOINT_BUSY")
	if busy != 0 or int(row.get("log", -2)) != int(row.get("checkpointed", -3)):
		return _failure("CACHE_CHECKPOINT_FAILED")
	return _success()


func _archive(directory: String, scope: String, reason: String, identity: Dictionary) -> Dictionary:
	var listed := _list_cache_files(directory)
	if not listed.get("ok", false):
		return listed
	var present: Array[String] = listed.get("data", {}).get("files", [])
	var files: Array[String] = []
	for name in CACHE_FILES:
		if present.has(name):
			files.append(name)
	if files.is_empty() or identity.has("db_version") != files.has("history.db"):
		return _failure("CACHE_ACTIVE_FILES_CHANGED")
	var created := MessageTime.get_now_ms()
	var backup_id := "%s%d-%d" % [CachePolicy.RECOVERY_PREFIX, created, randi()]
	var target := directory.path_join(backup_id)
	var staging := directory.path_join(".staging-" + backup_id)
	if DirAccess.make_dir_absolute(staging) != OK:
		return _failure("CACHE_ARCHIVE_STAGE_FAILED")
	var metadata := {
		"reason": reason,
		"scope": scope,
		"created_at_utc_ms": created,
		"contents": files,
		"db_version": int(identity.get("db_version", -1)),
		"application_id": int(identity.get("application_id", -1)),
	}
	var saved := _write_archive(directory, staging, target, metadata, files)
	if not saved.get("ok", false):
		if CachePolicy.remove_temporary_directory(staging) != OK:
			saved["recovery_detail"] = "CACHE_TEMP_CLEANUP_FAILED %s" % staging.get_file()
		return saved
	return _success({
		"backup_id": backup_id, "created_at_utc_ms": created,
		"contents": files, "bytes": saved.get("data", {}).get("bytes", 0), "reason": reason,
	})


func _write_archive(
	directory: String, staging: String, target: String, metadata: Dictionary, files: Array[String]
) -> Dictionary:
	var bytes := 0
	for name in files:
		var size := CachePolicy.copy_checked(directory.path_join(name), staging.path_join(name))
		if size < 0:
			return {"ok": false, "code": "CACHE_ARCHIVE_COPY_FAILED", "recovery_detail": name, "data": {}}
		bytes += size
	metadata["total_bytes"] = bytes
	var text := JSON.stringify(metadata)
	var manifest_path := staging.path_join(CachePolicy.RECOVERY_METADATA)
	var manifest := FileAccess.open(manifest_path, FileAccess.WRITE)
	if manifest == null:
		return _failure("CACHE_ARCHIVE_METADATA_FAILED")
	var stored := manifest.store_string(text)
	manifest.flush()
	var error := manifest.get_error()
	manifest.close()
	if not stored or error != OK or FileAccess.get_file_as_string(manifest_path) != text:
		return _failure("CACHE_ARCHIVE_METADATA_FAILED")
	if CachePolicy.read_manifest(manifest_path).is_empty():
		return _failure("CACHE_ARCHIVE_METADATA_FAILED")
	var parent := DirAccess.open(directory)
	if parent == null or CachePolicy.path_exists(parent, target.get_file()):
		return _failure("CACHE_ARCHIVE_PUBLISH_FAILED")
	if parent.rename(staging.get_file(), target.get_file()) != OK:
		return _failure("CACHE_ARCHIVE_PUBLISH_FAILED")
	return _success({"bytes": bytes + text.to_utf8_buffer().size()})


func _retire_active_files(directory: String, backup: Dictionary) -> Dictionary:
	var active := _list_cache_files(directory)
	var files: Array[String] = backup.get("contents", [])
	var present: Array[String] = active.get("data", {}).get("files", [])
	present.sort()
	var expected := files.duplicate()
	expected.sort()
	if not active.get("ok", false) or expected != present:
		return _failure("CACHE_ACTIVE_FILES_CHANGED")
	var removed: Array[String] = []
	for name in files:
		var error := DirAccess.remove_absolute(directory.path_join(name))
		if error != OK:
			var backup_id: String = backup.get("backup_id", "")
			var restored := _restore_sidecars(directory, backup_id, removed)
			var code := "CACHE_ACTIVE_REMOVE_FAILED" if restored else "CACHE_ACTIVE_RESTORE_FAILED"
			return {
				"ok": false, "code": code, "recovery_detail": "%s %s" % [name, error_string(error)], "data": {},
			}
		removed.append(name)
	return _success()


func _restore_sidecars(directory: String, backup_id: String, removed: Array[String]) -> bool:
	var parent := DirAccess.open(directory)
	if parent == null:
		return false
	var archived := directory.path_join(backup_id)
	var restored := true
	for name in removed:
		if CachePolicy.path_exists(parent, name):
			restored = false
		elif CachePolicy.copy_checked(archived.path_join(name), directory.path_join(name)) < 0:
			restored = false
	return restored


func _finish_recovery(scope: String, outcome: String, result: Dictionary, backup: Dictionary = {}) -> Dictionary:
	var notice := {
		"scope": scope, "outcome": outcome, "code": result.get("code", "CACHE_IO_ERROR"),
		"backup_id": backup.get("backup_id", ""), "bytes": backup.get("bytes", 0),
		"created_at_utc_ms": backup.get("created_at_utc_ms", MessageTime.get_now_ms()),
		"archived": not backup.is_empty(),
	}
	_notice_lock.lock()
	_notices[scope] = notice
	_notice_lock.unlock()
	var data: Dictionary = result.get("data", {})
	data["recovery"] = notice.duplicate()
	result["data"] = data
	result["detail"] = "%s %s %s bytes=%d %s %s" % [
		outcome, notice.get("code", ""), notice.get("backup_id", ""),
		notice.get("bytes", 0), backup.get("reason", ""), result.get("recovery_detail", ""),
	]
	return result


static func consume_last_recovery_notice(scope: String) -> Dictionary:
	_notice_lock.lock()
	var notice: Dictionary = _notices.get(scope, {})
	_notices.erase(scope)
	_notice_lock.unlock()
	return notice


static func _preserved(code: String, data: Dictionary = {}) -> Dictionary:
	return {"ok": false, "code": code, "data": data.merged({"state": "preserved"})}


func _validate() -> Dictionary:
	var tables := _validate_tables()
	if not tables.ok:
		return tables
	var columns := _validate_columns()
	if not columns.ok:
		return columns
	var indexes := _validate_indexes()
	if not indexes.ok:
		return indexes
	var violations := _access.query(Schema.FOREIGN_KEY_CHECK)
	if not violations.get("ok", false):
		return violations
	if not _access.get_rows(violations).is_empty():
		return _failure("CACHE_INTEGRITY_FAILED")
	var version := _version(_access)
	if not version.ok:
		return version
	if int(version.get("data", {}).get("db_version", -1)) != Schema.VERSION:
		return _failure("CACHE_VERSION_UNSUPPORTED")
	return _validate_scope()


func _validate_tables() -> Dictionary:
	var result := _access.query(Schema.SCHEMA_TABLES)
	if not result.get("ok", false):
		return result
	var tables := _schema_names(result)
	for table in Schema.REQUIRED_TABLES:
		if not tables.has(table):
			return _failure("CACHE_SCHEMA_INVALID")
	return _success()


func _validate_columns() -> Dictionary:
	for table in Schema.REQUIRED_COLUMNS:
		var result := _access.query(Schema.TABLE_COLUMNS % table)
		if not result.get("ok", false):
			return result
		var present := _schema_names(result)
		for column in Schema.REQUIRED_COLUMNS.get(table, []):
			if not present.has(column):
				return _failure("CACHE_SCHEMA_INVALID")
	return _success()


func _validate_indexes() -> Dictionary:
	for table in Schema.REQUIRED_INDEXES:
		var result := _access.query(Schema.TABLE_INDEXES % table)
		if not result.get("ok", false):
			return result
		var indexes := _schema_names(result)
		for index in Schema.REQUIRED_INDEXES.get(table, []):
			if not indexes.has(index):
				return _failure("CACHE_SCHEMA_INVALID")
	return _success()


func _schema_names(result: Dictionary) -> Array[String]:
	var names: Array[String] = []
	for row: Dictionary in _access.get_rows(result):
		names.append(str(row.get("name", "")))
	return names


## 结构就绪但缺少 scope 行时补建，避免「能查但永远写不进去」。
func _validate_scope() -> Dictionary:
	var repaired := _ensure_state_rows()
	if not repaired.ok:
		return repaired
	var result: Dictionary = _access.query(Schema.READ_SCOPE_KEY)
	if not result.ok:
		return result
	var row: Dictionary = _access.get_first_row(result)
	if row.is_empty():
		return _failure("CACHE_METADATA_INVALID")
	if str(row.get("scope_key", "")) != _scope:
		return _failure("STALE_SCOPE")
	var dynamics: Dictionary = _access.query(Schema.READ_DYNAMICS_STATE)
	if not dynamics.ok:
		return dynamics
	var dynamics_row: Dictionary = _access.get_first_row(dynamics)
	if dynamics_row.is_empty():
		return _failure("CACHE_METADATA_INVALID")
	return (
		_success()
		if str(dynamics_row.get("scope_key", "")) == _scope
		else _failure("STALE_SCOPE")
	)


## CREATE TABLE 成功但单行状态丢失（异常退出、外部误删）时补回，不重建整库。
func _ensure_state_rows() -> Dictionary:
	var chat: Dictionary = _access.query(Schema.READ_SCOPE_KEY)
	if not chat.ok:
		return chat
	if _access.get_first_row(chat).is_empty():
		var inserted_chat: Dictionary = _access.execute(Schema.INSTALL_CHAT_STATE, [_scope])
		if not inserted_chat.ok:
			return inserted_chat
	var dynamics: Dictionary = _access.query(Schema.READ_DYNAMICS_STATE)
	if not dynamics.ok:
		return dynamics
	if _access.get_first_row(dynamics).is_empty():
		var inserted_dynamics: Dictionary = _access.execute(
			Schema.INSTALL_DYNAMICS_STATE, [_scope]
		)
		if not inserted_dynamics.ok:
			return inserted_dynamics
	return _success()


## 重启恢复：sending 一律显式失败且不重发；waiting_history 超过 24 小时过期。
func _recover_delivery() -> Dictionary:
	var now := MessageTime.get_now_ms()
	var sending: Dictionary = _access.execute(Schema.RECOVER_SENDING, [now])
	if not sending.ok:
		return sending
	return _access.execute(
		Schema.RECOVER_EXPIRED_WAITING, [now, now - WAITING_HISTORY_TTL_MS]
	)


static func _big_endian_32(bytes: PackedByteArray, offset: int) -> int:
	return (
		(int(bytes[offset]) << 24)
		| (int(bytes[offset + 1]) << 16)
		| (int(bytes[offset + 2]) << 8)
		| int(bytes[offset + 3])
	)


static func _valid_scope(scope: String) -> bool:
	return scope.length() == 64 and scope.is_valid_hex_number(false)


static func _failure(code: String) -> Dictionary:
	return {"ok": false, "code": code, "data": {}}


static func _success(data: Dictionary = {}) -> Dictionary:
	return {"ok": true, "code": "OK", "data": data}
