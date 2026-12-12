extends "res://tests/support/test_harness.gd"

const ChatSession = preload("res://src/session/chat_session.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const FakeTransport = preload("res://tests/support/fake_transport.gd")
const HistorySync = preload("res://src/session/history_sync.gd")
const Transfer = preload("res://src/session/data_transfer_controller.gd")
const SESSION := {
	"server": "http://127.0.0.1", "username": "test-user", "user_id": "test-id",
	"message_token": "test-token", "character_id": "luotianyi",
}


class ExportApi extends "res://src/network/data_transfer_api.gd":
	var save_ok := true

	func export_data_async(
		_server: String, _token: String, _scope: String, _format: String,
		_destination: String, _directory: bool = false
	) -> Dictionary:
		_download_requested = true
		return {"ok": save_ok, "status": 200, "code": "OK" if save_ok else "IO_ERROR"}


class WaitingMedia extends "res://src/media/reply_audio.gd":
	func append_reply_audio(_id: String, _encoded: String, _options: Dictionary = {}) -> void:
		pass

	func play_reply(_id: String) -> void:
		pass


class DelayedWrite extends "res://src/session/message_persistence.gd":
	signal finish_write

	func apply_committed_async(_item: Dictionary, _epoch: String = "") -> Dictionary:
		await finish_write
		return {"ok": true, "data": {}}

	func apply_history_state_async(_state: Dictionary) -> Dictionary:
		return {"ok": true, "data": {"epoch_changed": false}}

	func save_page_async(_page: Dictionary, _context: Dictionary) -> Dictionary:
		return {"ok": true, "data": {}}


class RemoteHistory extends "res://src/session/history_fetcher.gd":
	var latest := 1
	var agent_indices: Array[int] = []
	var epoch := "original"
	var delay := 0
	var ranges: Array[Array] = []

	func _init() -> void:
		pass

	func cancel() -> void:
		pass

	func fetch_state_async(session: Dictionary) -> Dictionary:
		return {"ok": true, "data": {
			"user_id": session.user_id, "character_id": session.character_id,
			"history_epoch": epoch, "latest_index": latest,
		}}

	func item(index: int) -> Dictionary:
		return {
			"uuid": "%s-%d" % [epoch, index], "index": index, "source": "agent" if index in agent_indices else "user", "type": "text",
			"content": "message %d" % index, "timestamp": 1700000000 + index, "media": [],
		}

	func fetch_async(
		_session: Dictionary, after: int, through: int, _count: int = -1, _direction: String = "desc"
	) -> Dictionary:
		ranges.append([after, through])
		var items := []
		for index in range(after + 1, through + 1):
			items.append(item(index))
		var frames := delay
		delay = 0
		for frame in range(frames):
			await get_tree().process_frame
		return {"ok": true, "data": {
			"history_epoch": epoch, "snapshot_latest_index": through,
			"covered_range": {"after_index": after, "through_index": through},
			"has_more": false, "next_boundary": null, "items": items,
		}}


var _transport := FakeTransport.new()
var _remote := RemoteHistory.new()
var _chat: ChatSession


func _run_all() -> void:
	var logger := ClientLog.new("user://logs-test")
	_chat = ChatSession.new(_transport, logger, WaitingMedia.new(logger), HistorySync.new(_remote, null, logger))
	root.add_child(_chat)
	_remote.delay = 4
	_eq(_chat.start(SESSION), OK, "start")
	await _frames(2)
	_remote.latest = 2
	_transport.accept_connection()
	await _frames(6)
	_eq(_ids(), ["original-1", "original-2"], "ready during first page recovers login gap")
	await _reconnect_overlap()
	await _later_live_event()
	await _foreground()
	await _unpresented_replies()
	await _export_and_send(logger)
	_chat.queue_free()
	await _frames(2)
	logger.finish()


func _ids() -> Array:
	return _chat.get_messages().map(func(message: Dictionary) -> String: return message.id)


func _reconnect_overlap() -> void:
	_transport.disconnect_with(1006)
	_remote.latest = 4
	_remote.delay = 4
	_transport.accept_connection()
	await _frames(2)
	_transport.push_event("message.committed", {"history_epoch": _remote.epoch, "item": _remote.item(4)})
	_remote.latest = 5
	_chat.notification(Node.NOTIFICATION_APPLICATION_FOCUS_IN)
	_chat.notification(Node.NOTIFICATION_APPLICATION_RESUMED)
	await _frames(7)
	_eq(_ids(), ["original-1", "original-2", "original-3", "original-4", "original-5"],
		"offline gap and overlapping realtime event appear once in server order")
	_eq(_remote.ranges, [[0, 1], [1, 2], [2, 4], [4, 5]], "only missing intervals are requested")


func _later_live_event() -> void:
	_transport.disconnect_with(1006)
	_remote.latest = 6
	_remote.delay = 3
	_transport.accept_connection()
	await _frames(2)
	_remote.latest = 7
	_transport.push_event("message.committed", {"history_epoch": _remote.epoch, "item": _remote.item(7)})
	await _frames(5)
	_eq(_ids().slice(-2), ["original-6", "original-7"], "new realtime row follows older in-flight page")


func _foreground() -> void:
	_chat.notification(Node.NOTIFICATION_APPLICATION_FOCUS_IN)
	await _frames(2)
	var count := _remote.ranges.size()
	_chat.notification(Node.NOTIFICATION_APPLICATION_FOCUS_IN)
	await _frames(2)
	_eq(_remote.ranges.size(), count, "unchanged history does not download a page")
	_remote.epoch = "replaced"
	_remote.latest = 1
	_chat.notification(Node.NOTIFICATION_APPLICATION_FOCUS_IN)
	await _frames(3)
	_eq(_ids(), ["replaced-1"], "foreground detects replacement without history.changed")


func _agent_commit(index: int) -> void:
	_remote.latest = index
	_remote.agent_indices.append(index)
	_transport.push_event("message.committed", {"history_epoch": _remote.epoch, "item": _remote.item(index)})


func _unpresented_replies() -> void:
	_agent_commit(2)
	_eq(_ids().count("replaced-2"), 0, "formal reply still waits for live presentation")
	_transport.disconnect_with(1006)
	_transport.accept_connection()
	await _frames(3)
	_eq(_ids().count("replaced-2"), 1, "disconnect before agent_message restores formal reply once")

	_transport.push_agent_reply("replaced-3", "message 3")
	_agent_commit(3)
	_transport.push_agent_reply("replaced-4", "message 4")
	_agent_commit(4)
	_chat.notification(Node.NOTIFICATION_APPLICATION_FOCUS_IN)
	await _frames(3)
	_eq(_ids().count("replaced-4"), 0, "foreground refresh respects preceding reply playback")
	_transport.push_agent_reply("replaced-5", "message 5")
	_agent_commit(5)
	_remote.delay = 4
	_chat.notification(Node.NOTIFICATION_APPLICATION_FOCUS_IN)
	await _frames(2)
	_eq(_remote.ranges.back(), [4, 5], "another page is in flight when playback stops")
	_transport.disconnect_with(1006)
	_transport.accept_connection()
	await _frames(8)
	_eq(_ids(), ["replaced-1", "replaced-2", "replaced-3", "replaced-4", "replaced-5"],
		"disconnect during previous reply playback restores queued reply exactly once")
	_check(not _chat.get_history_state().incomplete, "replaying a queued reply does not report a history gap")

	var writer := DelayedWrite.new()
	_chat._history._persistence = writer
	_chat._history._is_open = true
	_agent_commit(6)
	_transport.disconnect_with(1006)
	writer.finish_write.emit()
	_transport.accept_connection()
	await _frames(3)
	_eq(_ids().count("replaced-6"), 1, "storage completion after disconnect cannot hide reply")
	_agent_commit(7)
	_transport.disconnect_with(1006)
	_transport.accept_connection()
	await _frames(3)
	writer.finish_write.emit()
	await _frames(2)
	_eq(_ids().count("replaced-7"), 1, "late write after reconnect cannot duplicate history row")


func _export_and_send(logger: ClientLog) -> void:
	var api := ExportApi.new(logger)
	var transfer := Transfer.new(logger, api)
	root.add_child(transfer)
	transfer.start(SESSION)
	transfer.export_finished.connect(_chat.reconnect_after_export)
	for save_ok in [true, false]:
		api.save_ok = save_ok
		var result := await transfer.export_async("all", "zip", "test.zip")
		_eq(result.ok, save_ok, "export outcome reflects local save")
		_eq(_chat.get_state().phase, "connecting", "export replaces detached connection")
		var before := _transport.sent.size()
		var id := _chat.send_text("after export")
		_ne(id, "", "pending send accepted while reconnecting")
		_eq(_transport.sent.size(), before, "do not send through old connection")
		_transport.accept_connection()
		await _frames(3)
		_eq(_transport.sent.size(), before + 1, "first message sent once after reconnect")
		_check(_ids().has("replaced-1"), "export preserves history")
	transfer.queue_free()
