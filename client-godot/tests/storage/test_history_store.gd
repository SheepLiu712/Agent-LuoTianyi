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
	for attempt: int in range(2):
		_check(database.execute("apply_committed", {
			"scope": SCOPE, "item": _item("m5", 5), "history_epoch": "epoch-1",
		}).get("ok", false), "committed replay %d" % attempt)
	_eq(_ids(database), ["m1", "m2", "m3", "m4", "m5"], "committed delivery deduplicated")
	_check_epoch_and_rollback(database)
	_eq(database.close(), OK, "close history database")
	_check(database.open(root, SCOPE).get("ok", false), "reopen history database")
	_eq(_ids(database), ["m1", "m2", "m3", "m4", "m5"], "history persists after reopen")
	_eq(database.close(), OK, "close reopened history")
	database = null
	_remove_tree(root)
	_check(not DirAccess.dir_exists_absolute(root), "temporary database removed")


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
