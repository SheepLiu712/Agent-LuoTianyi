extends "res://tests/support/test_harness.gd"

const Database = preload("res://src/storage/local_cache_database.gd")
const Access = preload("res://src/storage/sqlite_statement_executor.gd")
const LocalStore = preload("res://src/storage/local_message_store.gd")
const SCOPE: String = "4444444444444444444444444444444444444444444444444444444444444444"


func _run_all() -> void:
	var root: String = _temp_dir("storage-local")
	var database: Database = Database.new()
	_check(database.open(root, SCOPE).get("ok", false), "open local database")
	var original: Dictionary = {"event": "send", "payload": {"text": "identical text"}}
	for identity: String in ["request-a", "request-b", "request-c"]:
		var saved: Dictionary = database.execute("save_local", {
			"scope": SCOPE, "message": _message(identity), "entry": original,
		})
		_check(saved.get("ok", false), "save " + identity)
		_eq(saved.get("data", {}).get("created", false), true, "new local row")
	var replay: Dictionary = database.execute("save_local", {"scope": SCOPE, "message": _message("request-a")})
	_eq(replay.get("data", {}).get("created", true), false, "save existing is update")
	_eq(replay.get("data", {}).get("local_seq", 0), 1, "save retains original local sequence")
	for attempt: int in range(2):
		var updated: Dictionary = database.execute("update_local", {
			"scope": SCOPE, "message_id": "request-a", "patch": {"state": "sent", "server_uuid": "server-a"},
		})
		_check(updated.get("ok", false), "update replay %d" % attempt)
		_eq(updated.get("transaction", {}).get("phase", ""), "committed", "update transaction commits")
	var invalid: Dictionary = database.execute("update_local", {
		"scope": SCOPE, "message_id": "request-a", "patch": {"state": "invalid", "content": "bad"},
	})
	_eq(invalid.get("code", ""), "INVALID_INPUT", "invalid state rejected")
	_eq(invalid.get("transaction", {}).get("phase", ""), "rolled_back", "invalid update transaction rolls back")
	_eq(database.close(), OK, "close before independent local-store inspection")
	_inspect_and_delete(root.path_join(SCOPE).path_join("history.db"), original)
	database = null
	_remove_tree(root)
	_check(not DirAccess.dir_exists_absolute(root), "temporary database removed")


func _inspect_and_delete(path: String, original: Dictionary) -> void:
	var sqlite: Object = ClassDB.instantiate("SQLite")
	sqlite.set("path", path)
	sqlite.set("verbosity_level", 0)
	_check(sqlite.open_db(), "open independent local connection")
	var access: Access = Access.new(sqlite)
	var store: LocalStore = LocalStore.new(access)
	var first: Dictionary = access.get_first_row(access.query("SELECT * FROM local_messages WHERE id='request-a'"))
	_eq(first.get("state", ""), "sent", "replayed update retained state")
	_eq(first.get("content", ""), "identical text", "invalid update preserves content")
	_eq(JSON.parse_string(str(first.get("payload_json", ""))), original, "save replay preserves send payload")
	_eq(_identities(access), ["request-a", "request-b", "request-c"], "save/update do not duplicate rows")
	var entries: Array[Dictionary] = [{"id": "server-b", "client_request_id": "request-b"}]
	var removed: Dictionary = access.transaction(store.remove_confirmed_local.bind(entries), "confirm-by-request")
	_eq(removed.get("data", {}).get("ids", []), ["request-b"], "exact request ID removed")
	entries = [{"id": "server-a", "server_uuid": "server-a"}]
	removed = access.transaction(store.remove_confirmed_local.bind(entries), "confirm-by-uuid")
	_eq(removed.get("data", {}).get("ids", []), ["request-a"], "receipt UUID removed")
	_eq(store.remove_confirmed_local(entries).get("data", {}).get("ids", []), [], "confirm replay is no-op")
	_eq(_identities(access), ["request-c"], "same-content unconfirmed row survives")
	var rolled: Dictionary = access.transaction(func() -> Dictionary:
		var saved: Dictionary = store.save_local(_message("rolled-back"))
		if not saved.get("ok", false):
			return saved
		return Access.make_failure("TEST_ABORT")
	, "forced-abort")
	_eq(rolled.get("transaction", {}).get("phase", ""), "rolled_back", "actual transaction rolled back")
	_eq(_identities(access), ["request-c"], "transaction does not leave partial insert")
	_check(store.delete_local("request-c").get("ok", false), "delete remaining local row")
	_check(store.delete_local("request-c").get("ok", false), "repeated delete is idempotent")
	_eq(_identities(access), [], "local rows deleted")
	store = null
	access = null
	_check(sqlite.close_db(), "close independent local connection")
	sqlite = null


func _message(identity: String) -> Dictionary:
	return {
		"id": identity, "role": "user", "type": "text", "text": "identical text",
		"timestamp": 1700000000, "status": "pending",
	}


func _identities(access: Access) -> Array[String]:
	var identities: Array[String] = []
	var result: Dictionary = access.query("SELECT id FROM local_messages ORDER BY local_seq")
	_check(result.get("ok", false), "read local identities")
	for row: Dictionary in access.get_rows(result):
		identities.append(str(row.get("id", "")))
	return identities
