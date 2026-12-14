extends "res://tests/support/test_harness.gd"
## 验证损坏历史库的重建、归档失败后的重试和重建期间的账号切换。

const ClientLog = preload("res://src/logging/client_log.gd")
const Database = preload("res://src/storage/local_cache_database.gd")
const HistorySync = preload("res://src/session/history_sync.gd")
const MessagePersistence = preload("res://src/session/message_persistence.gd")
const ScopeSession = preload("res://src/storage/scope_session.gd")
const SQLiteWorker = preload("res://src/storage/sqlite_worker.gd")
const SCOPE := "2222222222222222222222222222222222222222222222222222222222222222"


class RemoteHistory extends "res://src/session/history_fetcher.gd":
	func _init() -> void:
		pass

	func cancel() -> void:
		pass

	func fetch_state_async(_session: Dictionary) -> Dictionary:
		return {"ok": true, "data": {
			"user_id": "local", "character_id": "luotianyi", "history_epoch": "epoch", "latest_index": 1,
		}}

	func fetch_async(
		_session: Dictionary, _after: int, _through: int, _count: int = -1, _direction: String = "desc"
	) -> Dictionary:
		return {"ok": true, "data": {
			"history_epoch": "epoch", "snapshot_latest_index": 1,
			"covered_range": {"after_index": 0, "through_index": 1}, "has_more": false, "next_boundary": null,
			"items": [{"uuid": "restored", "index": 1, "source": "user", "type": "text",
				"content": "restored", "timestamp": 1700000000, "media": []}],
		}}


func _run_all() -> void:
	var base := _temp_dir("history-recovery")
	var directory := base.path_join(SCOPE)
	_eq(DirAccess.make_dir_absolute(directory), OK, "create account directory")
	_write_text(directory.path_join("history.db"), "invalid header".repeat(12))
	var logger := ClientLog.new(base.path_join("logs"))
	var worker := SQLiteWorker.new(func() -> Database: return Database.new(), logger)
	root.add_child(worker)
	_check(worker.start().get("ok", false), "start worker")
	var session := ScopeSession.new(worker)
	var persistence := MessagePersistence.new(session)
	var history := HistorySync.new(RemoteHistory.new(), persistence, logger)
	root.add_child(history)
	history.start({"history_root": base, "scope": SCOPE, "character_id": "luotianyi"})
	await _wait_for_initial(history)
	var opened := history.get_state()
	_eq(opened.get("storage_code", ""), "CACHE_NOT_SQLITE", "remote page does not mask local open error")
	_check(opened.get("can_recover", false), "failed open exposes recovery eligibility")
	await _check_failure(history, directory)
	await history.reset_storage_async()
	var recovered := history.get_state()
	_eq(recovered.get("storage", ""), HistorySync.STATUS_READY, "retry reopens storage")
	_eq(recovered.get("recovery_notice", {}).get("outcome", ""), "rebuilt", "retry publishes backup notice")
	_check(not recovered.get("can_recover", true), "healthy cache cannot be reset again")
	var latest := await persistence.read_latest_async()
	var rows: Array[Dictionary] = []
	rows.assign(latest.get("data", {}).get("messages", []))
	_eq(rows.size(), 1, "retry persists the remote page")
	if not rows.is_empty():
		_eq(rows[0].get("id", ""), "restored", "remote message stored after retry")
	await _switch_during_reset(history, base)
	history.queue_free()
	await session.close_scope_async()
	worker.queue_free()
	await _frames(2)
	logger.finish()


func _check_failure(history: HistorySync, directory: String) -> void:
	var obstruction := directory.path_join("history.db-shm")
	_eq(DirAccess.make_dir_absolute(obstruction), OK, "block archive with a directory at the sidecar path")
	history.reset_storage_async()
	var pending := history.get_state()
	_eq(pending.get("storage", ""), HistorySync.STATUS_RESETTING, "reset is observable")
	_check(not pending.get("can_recover", true), "concurrent reset disabled")
	history.reset_storage_async()
	history.resync()
	while history.get_state().get("storage", "") == HistorySync.STATUS_RESETTING:
		await history.state_changed
	var failed := history.get_state()
	_eq(failed.get("storage", ""), HistorySync.STATUS_UNAVAILABLE, "failed recovery leaves resetting")
	_eq(failed.get("code", ""), "CACHE_IO_ERROR", "recovery exposes error code")
	_eq(failed.get("storage_code", ""), "CACHE_IO_ERROR", "service retains storage error")
	_eq(failed.get("recovery_notice", {}).get("outcome", ""), "original_preserved", "failure notice")
	_check(failed.get("can_recover", false), "failed recovery remains retryable")
	_eq(_read_text(directory.path_join("history.db")), "invalid header".repeat(12), "failed archive preserves bytes")
	_eq(DirAccess.remove_absolute(obstruction), OK, "remove temporary obstruction")


func _switch_during_reset(history: HistorySync, base: String) -> void:
	var damaged := "a".repeat(64)
	var directory := base.path_join(damaged)
	_eq(DirAccess.make_dir_absolute(directory), OK, "prepare another account")
	_write_text(directory.path_join("history.db"), "broken")
	history.start({"history_root": base, "scope": damaged})
	await _wait_for_initial(history)
	history.reset_storage_async()
	_eq(history.get_state().get("storage", ""), HistorySync.STATUS_RESETTING, "old reset in flight")
	history.start({"history_root": base, "scope": SCOPE})
	await _wait_for_initial(history)
	var current := history.get_state()
	_eq(current.get("storage", ""), HistorySync.STATUS_READY, "new account opened normally")
	_eq(current.get("recovery_notice", {}), {}, "old completion cannot publish notice to new account")
	_check(not current.get("can_recover", true), "new account has no stale recovery action")


func _wait_for_initial(history: HistorySync) -> void:
	while history.get_state().get("initial", -1) == HistorySync.HistoryPhase.FIRST_LOADING:
		await history.state_changed
	await process_frame
	_eq(history.get_state().get("initial", -1), HistorySync.HistoryPhase.COMPLETE, "remote history loaded")
