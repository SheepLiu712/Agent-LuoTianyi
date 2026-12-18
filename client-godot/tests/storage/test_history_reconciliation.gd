extends "res://tests/support/test_harness.gd"

const Database = preload("res://src/storage/local_cache_database.gd")
const Worker = preload("res://src/storage/sqlite_worker.gd")
const Scope = preload("res://src/storage/scope_session.gd")
const Persistence = preload("res://src/session/message_persistence.gd")
const Log = preload("res://src/logging/client_log.gd")
const SCOPE := "3333333333333333333333333333333333333333333333333333333333333333"
const EPOCH := "first"


func _run_all() -> void:
	var folder := _temp_dir("history-order")
	var logger := Log.new(folder.path_join("logs"))
	var worker := Worker.new(func(): return Database.new(), logger)
	root.add_child(worker)
	_check(worker.start().ok, "start storage")
	var store := Persistence.new(Scope.new(worker))
	_check((await store.open_scope_async(folder, SCOPE)).ok, "open history")
	_check((await store.apply_history_state_async({
		"user_id": "tester", "character_id": "agent", "history_epoch": EPOCH, "latest_index": 4,
	})).ok, "set scope")
	for index in [1, 2]:
		var welcome := _item(index)
		var playback := _live("old-%d" % index, welcome)
		playback.timestamp += index - 1
		store.save_live(playback)
		_check((await store.apply_committed_async(welcome, EPOCH)).ok, "welcome committed")
	store.save_live(_live("m3", _item(3)))
	_check((await store.apply_committed_async(_item(3), EPOCH)).ok, "commit after stream")
	store.save_live(_live("m3", _item(3)))
	var sent := _item(4)
	sent.source = "user"
	sent.client_request_id = "request"
	_check((await store.apply_committed_async(sent, EPOCH)).ok, "confirm user message")
	_check((await store.update_local_async("request", {"state": "sent"})).ok, "late receipt")
	_check((await store.flush_async()).ok, "confirmed message must not cause a close warning")
	_eq(_ids(await store.read_latest_async(1)), ["m4"], "no old replies below latest")
	_eq(_ids(await store.read_latest_async()), ["m1", "m2", "m3", "m4"], "welcome appears once")
	_check(not (await store.update_local_async("missing", {"state": "sent"})).ok, "unconfirmed missing")
	_eq((await store.flush_async()).data.dropped, 1, "unresolved write reported on exit")
	worker.begin_shutdown()
	worker.wait_to_finish()
	logger.finish()
	_check_upgrade(folder)


func _check_upgrade(folder: String) -> void:
	var sqlite: Object = ClassDB.instantiate("SQLite")
	sqlite.set("path", folder.path_join(SCOPE).path_join("history.db"))
	sqlite.set("verbosity_level", 0)
	_check(sqlite.open_db(), "open old cache")
	var access := preload("res://src/storage/sqlite_statement_executor.gd").new(sqlite)
	var old := preload("res://src/storage/local_message_store.gd").new(access)
	_check(old.save_local(_live("unconfirmed", _item(3))).ok, "unconfirmed identical text")
	for state in ["pending", "failed"]:
		_check(old.save_local({"id": state, "role": "user", "type": "text", "status": state}).ok, state)
	_check(sqlite.query("UPDATE local_messages SET id='m3' WHERE id='unconfirmed'"), "seed old duplicate")
	_check(old.save_local(_live("other", _item(3))).ok, "same text but separate message")
	sqlite.close_db()
	var db := Database.new()
	for attempt in range(2):
		_check(db.open(folder, SCOPE).ok, "open existing history")
		var page := db.execute("read_latest", {"scope": SCOPE, "limit": 1})
		_eq(_ids(page), ["m4", "pending", "failed", "other"], "preserve unresolved tail")
		var older := db.execute("read_before", {"scope": SCOPE, "anchor_id": "pending", "limit": 4})
		_eq(_ids(older), ["m1", "m2", "m3", "m4"], "no duplicates on pagination")
		db.close()


func _item(index: int) -> Dictionary:
	return {
		"uuid": "m%d" % index, "index": index, "source": "agent", "type": "text",
		"content": "line %d" % index, "timestamp": 1700000000 + index, "client_request_id": null,
	}


func _live(id: String, item: Dictionary) -> Dictionary:
	return {
		"id": id, "role": "assistant", "type": "text", "text": item.content,
		"timestamp": item.timestamp, "status": "received", "stream_complete": true,
	}


func _ids(page: Dictionary) -> Array:
	_check(page.ok, "read history")
	return page.data.messages.map(func(row: Dictionary): return row.id)
