extends SceneTree
const Outbox = preload("res://src/network/reliable_outbox.gd")
const Database = preload("res://src/storage/sqlite_history_database.gd")
var failures: Array[String] = []


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	_receipt_carries_formal_identity()
	_committed_removes_local_by_request_id()
	print("Message receipts: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)


func _check(condition: bool, label: String) -> void:
	if not condition:
		failures.append(label)
		print("FAIL: ", label)


func _receipt_carries_formal_identity() -> void:
	var outbox = Outbox.new()
	var seen: Array = []
	outbox.receipt_received.connect(func(id, receipt): seen.append([id, receipt]))
	var id: String = outbox.enqueue("user_text", {"message":"hi"}, true, 1000, false, "local-1")
	var packets: Array[Dictionary] = outbox.take_ready(1000, true)
	_check(id == "local-1" and packets.size() == 1, "local id is reused as client_msg_id")
	outbox.acknowledge("local-1", {"ok":true, "message_uuid":"server-1", "index":7,
		"history_epoch":"epoch-a", "client_request_id":"local-1", "duplicate":false}, 1001)
	_check(seen.size() == 1 and seen[0][1].message_uuid == "server-1"
		and int(seen[0][1].index) == 7, "ACK receipt preserves formal identity")


func _committed_removes_local_by_request_id() -> void:
	var root := "user://test-receipts-%d" % Time.get_ticks_usec()
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(root))
	var scope := "receipts".sha256_text()
	var database = Database.new()
	_check(database.open(root, scope).ok, "receipt database opens")
	var state: Dictionary = database.execute("apply_history_state", {"scope":scope, "state":{
		"user_id":"user-1", "character_id":"luotianyi", "history_epoch":"epoch-a", "latest_index":0}})
	_check(state.ok, "receipt epoch is installed")
	var saved: Dictionary = database.execute("save_local", {"scope":scope, "message":{
		"id":"local-1", "role":"user", "kind":"text", "content":"hi", "status":"sent",
		"timestamp":1767225600, "stream_complete":true}, "entry":{}})
	_check(saved.ok, "local outbox row is saved")
	var committed: Dictionary = database.execute("apply_committed", {"scope":scope, "history_epoch":"epoch-a", "item":{
		"uuid":"server-1", "index":1, "source":"user", "type":"text", "content":"hi",
		"timestamp":"2026-01-01 00:00:00", "client_request_id":"local-1", "media":[]}})
	_check(committed.ok, "committed event applies")
	var local: Dictionary = database._access.first_row(database._access.query("SELECT COUNT(*) AS count FROM local_messages WHERE id='local-1'"))
	var server: Dictionary = database._access.first_row(database._access.query("SELECT COUNT(*) AS count FROM messages WHERE id='server-1'"))
	_check(int(local.count) == 0 and int(server.count) == 1, "committed row replaces its local copy")
	database.close()
