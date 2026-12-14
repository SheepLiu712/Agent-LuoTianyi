extends "res://tests/support/test_harness.gd"

const ChatSession = preload("res://src/session/chat_session.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const FakeTransport = preload("res://tests/support/fake_transport.gd")

var _chat: ChatSession


func _run_all() -> void:
	_chat = ChatSession.new(FakeTransport.new(), ClientLog.new("user://logs-test"))
	root.add_child(_chat)
	_check_restored_window()
	_check_anchor_insertion()
	_check_history_before_local_only()
	_chat.queue_free()
	await _frames(2)


func _local(id: String) -> Dictionary:
	return {
		"id": id, "id_source": "local", "origin": "local", "content_origin": "local",
		"role": "user", "type": "text", "text": "local " + id, "timestamp": 1700000000,
		"status": "pending", "code": "", "stream_complete": true,
	}


func _server(id: String, index: int) -> Dictionary:
	return {
		"id": id, "id_source": "server", "origin": "history", "history": true,
		"role": "user", "type": "text", "text": "history " + id, "timestamp": 1700000010,
		"status": "received", "code": "", "index": index, "history_epoch": "epoch-1", "media": [],
	}


func _seed(messages: Array[Dictionary]) -> void:
	_chat._timeline.reset()
	_chat._on_history_local_history_loaded(messages)


func _ids(messages: Array[Dictionary]) -> Array[String]:
	var result: Array[String] = []
	for message: Dictionary in messages:
		result.append(str(message.get("id", "")))
	return result


func _check_restored_window() -> void:
	var shared: Dictionary = _server("anchor", 3)
	shared["text"] = "live content retained"
	shared["timestamp"] = null
	_seed([_server("outside-window", 1), shared, _local("tail-1"), _local("tail-2")])
	var page: Array[Dictionary] = [_server("older", 2), _server("anchor", 3), _server("anchor", 3)]
	_chat._on_history_local_history_loaded(page)
	var merged := _chat.get_messages()
	_eq(_ids(merged), ["older", "anchor", "tail-1", "tail-2"], "deduplicated page followed by ordered local tail")
	_eq(_chat._timeline.size(), 4, "merged identity map has no duplicates")
	for row in merged:
		_eq(_chat._timeline.get_message(str(row.get("id", ""))), row, "indexed row matches visible row")
	var anchor := _chat._timeline.get_message("anchor")
	_eq(anchor.get("text", ""), "live content retained", "existing UUID retains live text")
	_eq(anchor.get("timestamp", 0), 1700000010, "history fills missing timestamp")
	_check(not _chat._timeline.has_message("outside-window"), "server row outside window is not retained as local tail")
	_chat._on_history_local_history_loaded(page)
	_eq(_chat.get_messages(), merged, "appending local tail twice remains idempotent")


func _check_anchor_insertion() -> void:
	_seed([_server("anchor-a", 2), _local("between"), _server("anchor-b", 5), _local("tail")])
	var page: Array[Dictionary] = [
		_server("before-a", 1), _server("anchor-a", 2), _server("before-b", 4),
		_server("anchor-b", 5), _server("after-b", 6),
	]
	_chat._on_history_page_received(page)
	var expected: Array[String] = ["before-a", "anchor-a", "between", "before-b", "anchor-b", "tail", "after-b"]
	_eq(_ids(_chat.get_messages()), expected, "unknown rows insert before next anchor; trailing rows use latest tail")
	_chat._on_history_page_received(page)
	_eq(_ids(_chat.get_messages()), expected, "repeated page does not duplicate or reorder UUIDs")


func _check_history_before_local_only() -> void:
	_seed([_local("local-a"), _local("local-b")])
	var page: Array[Dictionary] = [_server("history-a", 1), _server("history-b", 2)]
	_chat._on_history_page_received(page)
	_eq(
		_ids(_chat.get_messages()), ["history-a", "history-b", "local-a", "local-b"],
		"history without server anchors precedes local-only tail"
	)
