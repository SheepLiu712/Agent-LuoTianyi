extends "res://tests/support/test_harness.gd"

const Database = preload("res://src/storage/local_cache_database.gd")
const SCOPE: String = "2222222222222222222222222222222222222222222222222222222222222222"
const OTHER_SCOPE: String = "abcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcd"


func _run_all() -> void:
	var root: String = _temp_dir("storage-scope")
	var database: Database = Database.new()
	var invalid: Array[String] = ["", "deadbeef", "a".repeat(63), "a".repeat(65), "g".repeat(64)]
	for scope: String in invalid:
		var rejected: Dictionary = database.open(root, scope)
		_eq(rejected.get("ok", true), false, "invalid scope rejected")
		_eq(rejected.get("code", ""), "INVALID_INPUT", "invalid scope code")
	_check(database.open(root, SCOPE).get("ok", false), "64 hex scope opens")
	for operation: String in ["read_latest", "save_local", "reset_scope", "clear_history", "close_scope"]:
		var rejected: Dictionary = database.execute(operation, {"scope": OTHER_SCOPE})
		_eq(rejected.get("ok", true), false, operation + " rejects another scope")
		_eq(rejected.get("code", ""), "STALE_SCOPE", operation + " scope error")
	var identity: Dictionary = {
		"user_id": "user-a", "character_id": "character-a", "history_epoch": "epoch", "latest_index": 0,
	}
	_check(database.execute("apply_history_state", {"scope": SCOPE, "state": identity}).get("ok", false),
		"set initial identity")
	identity["user_id"] = "user-b"
	var mismatch: Dictionary = database.execute("apply_history_state", {"scope": SCOPE, "state": identity})
	_eq(mismatch.get("code", ""), "HISTORY_IDENTITY_MISMATCH", "cross identity rejected")
	_eq(database.metadata().get("data", {}).get("user_id", ""), "user-a", "identity preserved")
	_eq(database.close(), OK, "close database")
	_tamper_scope(root.path_join(SCOPE).path_join("history.db"))
	var reopened: Dictionary = database.open(root, SCOPE)
	_eq(reopened.get("ok", true), false, "persisted scope mismatch rejected")
	_eq(reopened.get("code", ""), "STALE_SCOPE", "persisted scope mismatch code")
	_eq(database.close(), OK, "close rejected connection")
	database = null
	_remove_tree(root)
	_check(not DirAccess.dir_exists_absolute(root), "temporary database removed")


func _tamper_scope(path: String) -> void:
	var sqlite: Object = ClassDB.instantiate("SQLite")
	sqlite.set("path", path)
	sqlite.set("verbosity_level", 0)
	_check(sqlite.open_db(), "open scope mismatch fixture")
	_check(sqlite.query_with_bindings("UPDATE dynamic_state SET scope_key=?", [OTHER_SCOPE]),
		"replace dynamics scope fixture")
	_check(sqlite.close_db(), "close mismatch fixture")
	sqlite = null
