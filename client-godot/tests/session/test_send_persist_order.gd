extends "res://tests/support/test_harness.gd"

const ChatSession = preload("res://src/session/chat_session.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const FakeTransport = preload("res://tests/support/fake_transport.gd")

class OrderedTransport extends FakeTransport:
	var events: Array[String] = []

	func send_event(
		type: String, payload: Dictionary, durable: bool = false,
		parallel: bool = false, client_msg_id: String = ""
	) -> String:
		if type == "user_text":
			events.append("send")
		return super.send_event(type, payload, durable, parallel, client_msg_id)

class FakePersistence extends "res://src/session/message_persistence.gd":
	var events: Array[String] = []
	var tree: SceneTree
	var save_ok: bool = true
	var update_ok: bool = true
	var update_frames: int = 0
	var updates: Array[Dictionary] = []

	func save_local_async(_message: Dictionary, _entry: Dictionary = {}) -> Dictionary:
		events.append("save")
		for frame: int in range(2):
			await tree.process_frame
		return {"ok": save_ok, "code": "OK" if save_ok else "CACHE_WRITE_FAILED"}

	func update_local_async(message_id: String, patch: Dictionary) -> Dictionary:
		updates.append({"id": message_id, "patch": patch.duplicate(true)})
		for frame: int in range(update_frames):
			await tree.process_frame
		return {"ok": update_ok, "code": "OK" if update_ok else "CACHE_WRITE_FAILED"}

	func delete_local_async(_message_id: String) -> Dictionary:
		return {"ok": true}

var _transport: OrderedTransport
var _persistence: FakePersistence
var _chat: ChatSession
var _updates: Array[String] = []


func _run_all() -> void:
	await _normal_send()
	await _history_release_during_save()
	await _history_release_after_save()
	await _failed_save()
	await _retry_after_uncertain()
	await _ack_during_send_update()
	await _deleted_during_save()
	await _deleted_during_send_update()
	await _reset_during_send_update()


func _setup() -> void:
	_transport = OrderedTransport.new()
	_persistence = FakePersistence.new()
	_persistence.tree = self
	_persistence.events = _transport.events
	_chat = ChatSession.new(_transport, ClientLog.new("user://logs-test"), null, null, null, null, null, _persistence)
	root.add_child(_chat)
	_updates.clear()
	_chat._timeline.message_updated.connect(func(id: String, _fields: Array[String]) -> void: _updates.append(id))
	_transport.set_phase("ready")


func _cleanup() -> void:
	_chat.queue_free()
	await _frames(2)


func _normal_send() -> void:
	_setup()
	var id: String = _chat.send_text("persist first")
	_ne(id, "", "normal send accepted")
	_eq(_transport.events, ["save"], "network blocked while initial save is pending")
	_eq(_transport.sent.size(), 0, "no transport packet before save completion")
	await _frames(5)
	_eq(_transport.events, ["save", "send"], "successful save must precede send_event")
	_eq(_transport.sent.size(), 1, "one durable send after save")
	_eq(_message(id).get("status", ""), "sending", "successful handoff status")
	await _cleanup()


func _history_release_during_save() -> void:
	_setup()
	_chat._delivery.set_waiting_history(true)
	var id := _chat.send_text("history first")
	_chat._delivery.release_history_boundary()
	_eq(_transport.sent.size(), 0, "history release cannot bypass an unfinished save")
	await _frames(5)
	_eq(_transport.events, ["save", "send"], "save releases the message once")
	_eq(_message(id).get("status"), "sending", "saved message leaves history wait")
	await _cleanup()


func _history_release_after_save() -> void:
	_setup()
	_chat._delivery.set_waiting_history(true)
	var first := _chat.send_text("saved first")
	var second := _chat.send_text("removed before release")
	await _frames(5)
	_eq(_transport.sent.size(), 0, "saved messages wait for the history boundary")
	_check(await _chat.delete_message_async(second), "remove queued message")
	_chat._delivery.release_history_boundary()
	_transport.set_phase("ready")
	await _frames(3)
	_eq(_transport.events, ["save", "save", "send"], "only the remaining intent is sent once")
	_eq(_message(first).get("status"), "sending", "history releases the saved message")
	await _cleanup()


func _failed_save() -> void:
	_setup()
	_persistence.save_ok = false
	var id: String = _chat.send_text("must stay local")
	await _frames(5)
	_eq(_transport.events, ["save"], "failed save cannot reach send_event")
	_eq(_transport.sent.size(), 0, "failed save produces no packets")
	_eq(_message(id).get("status", ""), "failed", "failed save status")
	_eq(_message(id).get("code", ""), "CACHE_WRITE_FAILED", "failed save code")
	await _cleanup()


func _retry_after_uncertain() -> void:
	_setup()
	var id := _chat.send_text("manual retry")
	await _frames(5)
	_transport.send_delivery(id, "uncertain")
	_eq(_message(id).get("code", ""), "DELIVERY_UNCERTAIN", "uncertain is a visible delivery failure")
	_eq(_transport.sent.size(), 1, "uncertain cannot automatically resend")
	_check(await _chat.retry_message_async(id), "explicit retry accepted")
	_eq(_transport.events, ["save", "send", "save", "send"], "retry persists before resending")
	_eq(_transport.sent.back().get("wire_id", ""), id, "retry retains local identity")
	_eq(_message(id).get("status", ""), "sending", "retry returns to sending")
	_eq(_message(id).get("code", "x"), "", "retry clears uncertainty")
	_transport.send_delivery(id, "sent", "OK")
	_check(not await _chat.retry_message_async(id), "confirmed message cannot be retried")
	await _cleanup()


func _ack_during_send_update() -> void:
	_setup()
	_persistence.update_frames = 6
	_persistence.update_ok = false
	var id := _chat.send_text("ack before storage returns")
	await _frames(4)
	_transport.send_receipt(id, {"message_uuid": "remote", "client_request_id": id, "index": 7})
	_transport.send_delivery(id, "sent", "OK")
	await _frames(8)
	_eq(_message(id).get("status", ""), "sent", "late failed sending write cannot override ACK")
	var latest: Dictionary = _persistence.updates.back()
	_eq(latest.get("id", ""), id, "persistence uses local primary key after ACK")
	_eq(latest.get("patch", {}).get("server_uuid", ""), "remote", "delivery write includes receipt identity")
	_eq(latest.get("patch", {}).get("state", ""), "sent", "last persisted state follows transport")
	await _cleanup()


func _deleted_during_save() -> void:
	_setup()
	_persistence.save_ok = false
	var id: String = _chat.send_text("deleted before save resolves")
	var original := _message(id)
	_check(await _chat.delete_message_async(id), "delete accepted during initial save")
	await _frames(5)
	_check(not _updates.has(id), "late save cannot publish an update for deleted message")
	_eq(_chat.get_messages().size(), 0, "late failed save cannot restore deleted message")
	_eq(original.get("status", ""), "pending", "late failed save cannot mutate detached message")
	_eq(_persistence.updates.size(), 0, "late failed save cannot persist failure after delete")
	_eq(_transport.sent.size(), 0, "deleted message cannot send after save resolves")
	await _cleanup()


func _deleted_during_send_update() -> void:
	_setup()
	_persistence.update_ok = false
	_persistence.update_frames = 6
	var id: String = _chat.send_text("delete after handoff")
	await _frames(4)
	_eq(_transport.sent.size(), 1, "send happened before delete")
	_eq(_persistence.updates.size(), 1, "send-state write is suspended")
	var original := _message(id)
	_updates.clear()
	_check(await _chat.delete_message_async(id), "delete accepted during send-state write")
	await _frames(8)
	_check(not _updates.has(id), "late send-state write cannot update deleted message")
	_eq(original.get("status", ""), "sending", "late failed write cannot mark deleted message failed")
	_eq(_persistence.updates.size(), 1, "no second failure write after delete")
	_eq(_chat.get_messages().size(), 0, "deleted send stays absent")
	await _cleanup()


func _reset_during_send_update() -> void:
	_setup()
	_persistence.update_ok = false
	_persistence.update_frames = 6
	var id: String = _chat.send_text("reset after handoff")
	await _frames(4)
	var original := _message(id)
	_chat._delivery.reset_session()
	await _frames(8)
	_eq(_message(id), original, "late write cannot change a row after delivery reset")
	_eq(original.get("status", ""), "sending", "old delivery epoch cannot apply late failed write")
	_eq(original.get("code", ""), "", "old epoch cannot add DELIVERY_UNCERTAIN")
	_eq(_persistence.updates.size(), 1, "old epoch cannot schedule failure write")
	await _cleanup()


func _message(id: String) -> Dictionary:
	return _chat._timeline.get_message(id)
