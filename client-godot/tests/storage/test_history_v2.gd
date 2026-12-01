extends SceneTree
const Database = preload("res://src/storage/sqlite_history_database.gd")
const Schema = preload("res://src/storage/history_schema.gd")
const LegacySchema = preload("res://tests/support/history_schema_fixture.gd")
var failures: Array[String] = []
var root_path := ""


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	root_path = "user://test-history-v2-%d" % Time.get_ticks_usec()
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(root_path))
	_migrates_v101_preserving_outbox()
	await _epoch_clears_coverage_and_rejects_late_page()
	print("History v2 storage: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)


func _check(condition: bool, label: String) -> void:
	if not condition:
		failures.append(label)
		print("FAIL: ", label)


func _scope(suffix: String) -> String:
	return suffix.sha256_text()


func _migrates_v101_preserving_outbox() -> void:
	var scope := _scope("migration")
	var database = Database.new()
	_check(database.open(root_path, scope).ok, "create current schema")
	database._access.execute_block("DROP TABLE message_media; DROP TABLE history_coverage; DROP TABLE messages; DROP TABLE local_messages; DROP TABLE sync_state; DROP TABLE dynamic_comments; DROP TABLE dynamic_posts; DROP TABLE dynamic_state;")
	database._access.execute_block(LegacySchema.v101())
	database._access.execute(Schema.INSTALL_CHAT_STATE, [scope])
	database._access.execute(Schema.INSTALL_DYNAMICS_STATE, [scope])
	database._access.execute("INSERT INTO local_messages(id,local_seq,role,kind,content,sent_ts_ms,state,error_code,stream_complete,payload_json,attempts,created_at_ms,updated_at_ms) VALUES('pending',1,'user','text','keep',1,'pending','',1,'{}',0,1,1)")
	database._access.execute("INSERT INTO messages(id,server_index,role,kind,content,sent_ts_ms,created_at_ms) VALUES('offset-cache',4,'agent','text','old',1,1)")
	database._access.execute("PRAGMA user_version=101")
	database.close()
	database = Database.new()
	var upgraded: Dictionary = database.open(root_path, scope)
	_check(upgraded.ok, "v101 migration succeeds")
	_check(int(database._access.first_row(database._access.query("PRAGMA user_version")).user_version) == Schema.VERSION, "current version is committed")
	_check(int(database._access.first_row(database._access.query("SELECT COUNT(*) AS count FROM local_messages WHERE id='pending'")).count) == 1, "pending outbox survives migration")
	_check(int(database._access.first_row(database._access.query("SELECT COUNT(*) AS count FROM messages")).count) == 0, "offset slots are invalidated")
	database.close()


func _open(scope: String) -> RefCounted:
	var database = Database.new()
	_check(database.open(root_path, scope).ok, "open history scope")
	return database


func _state(database: RefCounted, scope: String, epoch: String) -> Dictionary:
	return database.execute("apply_history_state", {"scope": scope, "state": {
		"user_id": "user-1", "character_id": "luotianyi", "history_epoch": epoch, "latest_index": 3}})


func _page(epoch: String) -> Dictionary:
	return {"history_epoch": epoch, "snapshot_latest_index": 3,
		"items": [
			{"uuid": "m-1", "index": 1, "source": "user", "type": "image", "content": "",
				"timestamp": "2026-01-01 00:00:00", "client_request_id": "send-1",
				"media": [{"purpose": "image", "available": true, "mime_type": "image/png", "byte_length": 12}]},
			{"uuid": "m-3", "index": 3, "source": "agent", "type": "text", "content": "hello",
				"timestamp": "2026-01-01 00:00:01", "media": []}],
		"covered_range": {"after_index": 0, "through_index": 3}, "has_more": false, "next_boundary": null}


func _epoch_clears_coverage_and_rejects_late_page() -> void:
	var scope := _scope("epoch")
	var database := _open(scope)
	_check(_state(database, scope, "epoch-a").ok, "initial epoch persists")
	var saved: Dictionary = database.execute("save_page", {"scope": scope,
		"page": _page("epoch-a"), "context": {"direction": "initial", "through_index": 3}})
	_check(saved.ok, "formal-index page saves")
	var row: Dictionary = database._access.first_row(database._access.query("SELECT * FROM messages WHERE id='m-1'"))
	_check(int(row.server_index) == 1 and str(row.user_id) == "user-1" and str(row.history_epoch) == "epoch-a" and str(row.client_request_id) == "send-1", "message identity and media metadata persist")
	_check(int(database._access.first_row(database._access.query("SELECT COUNT(*) AS count FROM message_media WHERE message_id='m-1' AND purpose='image' AND status='available' AND mime_type='image/png'")).count) == 1, "media status persists")
	var changed: Dictionary = _state(database, scope, "epoch-b")
	_check(changed.ok and changed.data.epoch_changed, "new epoch invalidates old coverage")
	var stale: Dictionary = database.execute("save_page", {"scope": scope,
		"page": _page("epoch-a"), "context": {"direction": "initial", "through_index": 3}})
	_check(not stale.ok and stale.code == "HISTORY_EPOCH_MISMATCH", "late old-epoch page is rejected")
	var meta: Dictionary = database.metadata()
	_check(meta.ok and meta.data.coverage.is_empty() and int(meta.data.latest_index) == 3, "coverage resets before refilling")
	database.close()
