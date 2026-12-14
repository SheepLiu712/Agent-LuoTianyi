extends "res://tests/support/test_harness.gd"
## 验证打开失败后仍能重建当前作用域，过期重建请求无法改写其他账号的库。

const ClientLog = preload("res://src/logging/client_log.gd")
const Database = preload("res://src/storage/local_cache_database.gd")
const HistoryRecoveryService = preload("res://src/session/history_recovery_service.gd")
const MessagePersistence = preload("res://src/session/message_persistence.gd")
const ScopeSession = preload("res://src/storage/scope_session.gd")
const SQLiteWorker = preload("res://src/storage/sqlite_worker.gd")
const SCOPE := "2222222222222222222222222222222222222222222222222222222222222222"
const OTHER_SCOPE := "abcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcd"


func _run_all() -> void:
	var root_path := _temp_dir("scope-recovery")
	_seed_other_account(root_path)
	var logger := ClientLog.new(root_path.path_join("logs"))
	var worker := SQLiteWorker.new(func() -> Database: return Database.new(), logger)
	root.add_child(worker)
	_check(worker.start().get("ok", false), "start SQLite worker")
	var session := ScopeSession.new(worker)
	var persistence := MessagePersistence.new(session)
	var recovery := HistoryRecoveryService.new(persistence)
	var directory := root_path.path_join(SCOPE)
	_eq(DirAccess.make_dir_recursive_absolute(directory), OK, "create corrupt cache directory")
	_write_text(directory.path_join("history.db"), "corrupt")
	_write_text(directory.path_join("history.db-wal"), "preserve wal")
	var failed_open := await session.ensure_open_async(root_path, SCOPE)
	_check(not failed_open.get("ok", true), "corrupt cache cannot open")
	_check(not session.is_open(), "failed connection remains closed")
	_eq((await persistence.read_latest_async()).get("code", ""), "STORAGE_UNAVAILABLE", "ordinary reads blocked")
	recovery.observe_open(root_path, SCOPE, failed_open)
	_check(recovery.can_recover(str(failed_open.get("code", ""))), "failed open offers recovery")
	var old_epoch := session.reset_epoch(root_path, SCOPE)
	var other_open := await session.ensure_open_async(root_path, OTHER_SCOPE)
	_check(other_open.get("ok", false), "switch to another account scope")
	_check(not recovery.can_recover(""), "old service cannot target another account")
	var wrong_root := await worker.submit(SQLiteWorker.OP_RESET_SCOPE, {
		"root": directory, "scope": OTHER_SCOPE,
	}).wait_async()
	_eq(wrong_root.get("code", ""), "STALE_SCOPE", "worker checks root as well as scope")
	var stale := await persistence.reset_scope_async(old_epoch)
	_eq(stale.get("code", ""), "STALE_SCOPE", "old reset epoch is rejected")
	_eq(await _read_other_account(session), "keep", "stale recovery preserves current account")
	var current_open := await session.ensure_open_async(root_path, SCOPE)
	recovery = HistoryRecoveryService.new(persistence)
	recovery.observe_open(root_path, SCOPE, current_open)
	var rebuilt := await recovery.recover_async("")
	_check(rebuilt.get("ok", false), "closed corrupt cache can be rebuilt")
	_eq(rebuilt.get("data", {}).get("recovery", {}).get("outcome", ""), "rebuilt", "rebuild outcome")
	_check(session.is_open(), "rebuilt cache is open")
	_check(not recovery.get_state(str(current_open.get("code", ""))).get("can_recover", true),
		"successful recovery clears eligibility")
	var notice: Dictionary = recovery.get_state("").get("recovery_notice", {})
	_check(not str(notice.get("backup_id", "")).is_empty(), "recovery notice contains backup id")
	var backup := root_path.path_join(SCOPE).path_join(str(notice.get("backup_id", "")))
	_eq(_read_text(backup.path_join("history.db")), "corrupt", "original bytes archived")
	_eq(_read_text(backup.path_join("history.db-wal")), "preserve wal", "WAL archived with main file")
	_eq(Database.consume_last_recovery_notice(SCOPE), {}, "service consumed the recovery notice")
	_check((await persistence.read_latest_async()).get("ok", false), "new database accepts reads")
	await session.close_scope_async()
	worker.begin_shutdown()
	worker.wait_to_finish()
	worker.queue_free()
	await _frames(2)
	logger.finish()


func _seed_other_account(root_path: String) -> void:
	var database := Database.new()
	_check(database.open(root_path, OTHER_SCOPE).get("ok", false), "seed other scope")
	var saved := database.execute("save_local", {
		"scope": OTHER_SCOPE,
		"message": {"id": "keep", "role": "user", "type": "text", "text": "keep", "timestamp": 1},
		"entry": {},
	})
	_check(saved.get("ok", false), "save other account record")
	_check(database.close() == OK, "close seeded database")


func _read_other_account(session: ScopeSession) -> String:
	var result: Dictionary = await session.submit_async("read_latest", {"limit": 10})
	var rows: Array[Dictionary] = []
	rows.assign(result.get("data", {}).get("messages", []))
	return str(rows[0].get("content", "")) if not rows.is_empty() else ""
