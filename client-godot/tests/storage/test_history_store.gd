extends "res://tests/support/test_harness.gd"

const Database = preload("res://src/storage/local_cache_database.gd")
const SCOPE: String = "3333333333333333333333333333333333333333333333333333333333333333"


func _run_all() -> void:
	var root: String = _temp_dir("storage-history")
	var database: Database = Database.new()
	_check(database.open(root, SCOPE).get("ok", false), "open history database")
	var state: Dictionary = {
		"user_id": "tester", "character_id": "agent", "history_epoch": "epoch-1", "latest_index": 4,
	}
	_check(database.execute("apply_history_state", {"scope": SCOPE, "state": state}).get("ok", false),
		"apply history identity")
	_save_page(database, [_item("m3", 3), _item("m4", 4)], 2, 4, true)
	_save_page(database, [_item("m3", 3), _item("m4", 4)], 2, 4, true)
	_eq(_ids(database), ["m3", "m4"], "replayed latest page is idempotent")
	_save_page(database, [_item("m1", 1), _item("m2", 2)], 0, 2, false)
	_save_page(database, [_item("m1", 1), _item("m2", 2)], 0, 2, false)
	_eq(_ids(database), ["m1", "m2", "m3", "m4"], "two pages produce one ordered timeline")
	var before: Dictionary = database.execute("read_before", {"scope": SCOPE, "anchor_id": "m3", "limit": 2})
	_eq(_message_ids(before), ["m1", "m2"], "pagination before anchor")
	var meta: Dictionary = database.metadata().get("data", {})
	_eq(meta.get("coverage", []), [{"lo": 0, "hi": 4}], "replayed coverage merges once")
	_eq(meta.get("gaps", [1]), [], "complete coverage has no gaps")
	_check(database.execute("save_local", {"scope": SCOPE, "message": {
		"id": "request-5", "role": "user", "type": "text", "text": "m5", "timestamp": 1700000005,
		"status": "sent", "server_uuid": "m5", "history_epoch": "epoch-1",
	}}).get("ok", false), "save local echo with receipt UUID")
	_eq(_ids(database), ["m1", "m2", "m3", "m4", "request-5"], "ACK retains local key before commit")
	for attempt: int in range(2):
		var committed := database.execute("apply_committed", {
			"scope": SCOPE, "item": _item("m5", 5), "history_epoch": "epoch-1",
		})
		_check(committed.get("ok", false), "committed replay %d" % attempt)
		_eq(committed.get("data", {}).get("removed", []), ["request-5"] if attempt == 0 else [],
			"commit without client_request_id reconciles once by receipt UUID")
	_eq(_ids(database), ["m1", "m2", "m3", "m4", "m5"], "committed delivery deduplicated")
	_check_epoch_and_rollback(database)
	_eq(database.close(), OK, "close history database")
	_check(database.open(root, SCOPE).get("ok", false), "reopen history database")
	_eq(_ids(database), ["m1", "m2", "m3", "m4", "m5"], "history persists after reopen")
	_check(database.execute("save_local", {"scope": SCOPE, "message": {
		"id": "pending", "role": "user", "type": "text", "text": "local", "timestamp": 1700000001,
		"status": "pending"}, "entry": {"event": "send"}}).ok, "save pending before cleanup")
	_check(database.execute("save_local", {"scope": SCOPE, "message": {
		"id": "partial", "role": "assistant", "type": "text", "text": "unfinished", "timestamp": 1700000002,
		"status": "received", "stream_complete": false}, "entry": {}}).ok, "save interrupted reply")
	_check(database.execute("clear_history", {"scope": SCOPE}).ok, "clear confirmed history")
	_eq(database.close(), OK, "close reopened history")
	_check(database.open(root, SCOPE).ok, "reopen after cleanup")
	_eq(_ids(database), ["pending", "partial"], "outstanding messages survive")
	_eq(database.metadata().data.coverage, [], "no false coverage after cleanup")
	_eq(database.metadata().data.next_end, -1, "local paging cursor cleared")
	_eq(database.metadata().data.baseline_index, -1, "local baseline cleared")
	_save_page(database, [_item("m4", 4), _item("m5", 5)], 3, 5, true)
	_eq(_ids(database), ["m4", "m5", "pending", "partial"], "server history can repopulate without losing pending text")
	database.close()
	database = null
	_remove_tree(root)
	_check(not DirAccess.dir_exists_absolute(root), "temporary database removed")
	_check_reconnect_page()


func _check_reconnect_page() -> void:
	var root := _temp_dir("storage-reconnect")
	var database := Database.new()
	_check(database.open(root, SCOPE).ok, "open before reconnect")
	var state := {"user_id": "tester", "character_id": "agent", "history_epoch": "epoch-1", "latest_index": 6}
	_check(database.execute("apply_history_state", {"scope": SCOPE, "state": state}).ok, "reconnect summary")
	_save_page(database, [_item("m3", 3), _item("m4", 4)], 2, 4, true)
	_check(database.execute("apply_committed", {
		"scope": SCOPE, "item": _item("m5", 5), "history_epoch": "epoch-1",
	}).ok, "realtime message arrives during reconnect")
	var saved := database.execute("save_page", {
		"scope": SCOPE, "page": _page([_item("m5", 5), _item("m6", 6)], 4, 6, false),
		"context": {"page_size": 30, "after_index": 4, "through_index": 6, "direction": "latest"},
	})
	_check(saved.ok, "save missed messages overlapping a realtime message")
	_eq(database.close(), OK, "close after reconnect")
	_check(database.open(root, SCOPE).ok, "restore after reconnect")
	_eq(_ids(database), ["m3", "m4", "m5", "m6"], "one ordered copy after restart")
	_eq(database.metadata().data.next_end, 2, "reconnect preserves earlier history cursor")
	_eq(database.close(), OK, "close restored history")


func _check_epoch_and_rollback(database: Database) -> void:
	var previous: Dictionary = database.metadata().get("data", {}).duplicate(true)
	var rejected: Dictionary = database.execute("apply_committed", {
		"scope": SCOPE, "item": _item("wrong-epoch", 6), "history_epoch": "old-epoch",
	})
	_eq(rejected.get("code", ""), "HISTORY_EPOCH_MISMATCH", "committed epoch mismatch")
	var page: Dictionary = _page([_item("wrong-page", 6)], 0, 6, false)
	page["history_epoch"] = "old-epoch"
	rejected = database.execute("save_page", {"scope": SCOPE, "page": page, "context": {"page_size": 10}})
	_eq(rejected.get("code", ""), "HISTORY_EPOCH_MISMATCH", "page epoch mismatch")
	page = _page([_item("m6", 6), _item("m1", 7)], 0, 7, false)
	rejected = database.execute("save_page", {"scope": SCOPE, "page": page, "context": {"page_size": 10}})
	_eq(rejected.get("code", ""), "HISTORY_IDENTITY_CONFLICT", "page identity conflict")
	_eq(rejected.get("transaction", {}).get("phase", ""), "rolled_back", "page rolls back after first write")
	_eq(database.metadata().get("data", {}), previous, "rejected writes preserve metadata")
	_eq(_ids(database), ["m1", "m2", "m3", "m4", "m5"], "first row of rejected page also rolled back")


func _save_page(database: Database, items: Array[Dictionary], lo: int, hi: int, more: bool) -> void:
	var result: Dictionary = database.execute("save_page", {
		"scope": SCOPE, "page": _page(items, lo, hi, more),
		"context": {"page_size": 2, "through_index": hi, "direction": "initial" if hi == 4 else "before"},
	})
	_check(result.get("ok", false), "save page (%d,%d]: %s" % [lo, hi, result])


func _page(items: Array[Dictionary], lo: int, hi: int, more: bool) -> Dictionary:
	return {
		"items": items, "history_epoch": "epoch-1", "covered_range": {"after_index": lo, "through_index": hi},
		"snapshot_latest_index": maxi(hi, 4), "has_more": more, "next_boundary": lo if more else null,
	}


func _item(identity: String, index: int) -> Dictionary:
	return {
		"uuid": identity, "index": index, "source": "user", "type": "text",
		"content": identity, "timestamp": 1700000000 + index, "media": [],
	}


func _ids(database: Database) -> Array[String]:
	return _message_ids(database.execute("read_latest", {"scope": SCOPE, "limit": 100}))


func _message_ids(result: Dictionary) -> Array[String]:
	_check(result.get("ok", false), "read timeline succeeds")
	var identities: Array[String] = []
	for message: Dictionary in result.get("data", {}).get("messages", []):
		identities.append(str(message.get("id", "")))
	return identities
