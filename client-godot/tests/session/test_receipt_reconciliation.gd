extends "res://tests/support/test_harness.gd"

const ChatSession = preload("res://src/session/chat_session.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const FakeTransport = preload("res://tests/support/fake_transport.gd")
const HistorySync = preload("res://src/session/history_sync.gd")

class FakeFetcher extends "res://src/session/history_fetcher.gd":
	func _init() -> void:
		pass

	func cancel() -> void:
		pass

class FakePersistence extends "res://src/session/message_persistence.gd":
	var removed_id: String = ""

	func apply_committed_async(_item: Dictionary, _expected_epoch: String = "") -> Dictionary:
		return {"ok": true, "data": {"removed": [removed_id]}}

var _transport: FakeTransport
var _chat: ChatSession
var _history: HistorySync
var _persistence: FakePersistence


func _run_all() -> void:
	var logger: ClientLog = ClientLog.new("user://logs-test")
	_transport = FakeTransport.new()
	_persistence = FakePersistence.new()
	_history = HistorySync.new(FakeFetcher.new(), _persistence, logger)
	_chat = ChatSession.new(_transport, logger, null, _history)
	root.add_child(_chat)
	_history._session = {"history_epoch": "epoch-1", "character_id": "test-character", "latest_index": 0}
	_history._is_open = true
	_transport.set_phase("ready")
	await _receipt_then_delivery()
	await _committed_order(false)
	await _committed_order(true)
	await _processing_failures()
	_chat.queue_free()
	await _frames(2)


func _send(text: String) -> String:
	var id: String = _chat.send_text(text)
	await _frames(2)
	_ne(id, "", "local send accepted: " + text)
	return id


func _receipt(id: String, uuid: String, index: int) -> Dictionary:
	return {"message_uuid": uuid, "index": index, "history_epoch": "epoch-1", "client_request_id": id}


func _receipt_then_delivery() -> void:
	var id: String = await _send("receipt before delivery")
	_transport.send_receipt(id, _receipt(id, "server-receipt", 11))
	await _frames(2)
	var message := _chat._timeline.get_message(id)
	_eq(message.get("id", ""), id, "receipt preserves local bubble ID")
	_check(not _chat._timeline.has_message("server-receipt"), "receipt cannot create a second primary key")
	_eq(message.get("server_uuid", ""), "server-receipt", "receipt writes server UUID")
	_eq(message.get("server_index", -1), 11, "receipt writes server index")
	_eq(message.get("history_epoch", ""), "epoch-1", "receipt writes epoch")
	_eq(message.get("client_request_id", ""), id, "receipt preserves client request identity")
	_transport.send_delivery(id, "sent", "OK")
	await _frames(2)
	message = _chat._timeline.get_message(id)
	_eq(message.get("status", ""), "sent", "delivery after receipt reaches sent")
	_eq(message.get("server_uuid", ""), "server-receipt", "delivery preserves receipt identity")
	_transport.send_receipt("unknown-wire", _receipt(id, "server-receipt", 11))
	await _frames(2)
	message = _chat._timeline.get_message(id)
	_eq(message.get("server_index", -1), 11, "unknown wire resolves through client_request_id")


func _committed_order(committed_first: bool) -> void:
	var suffix: String = "first" if committed_first else "last"
	var id: String = await _send("committed " + suffix)
	var uuid: String = "server-committed-" + suffix
	var index: int = 13 if committed_first else 12
	var item: Dictionary = {
		"uuid": uuid, "index": index, "history_epoch": "epoch-1", "client_request_id": id,
		"source": "user", "type": "text", "content": "committed " + suffix,
		"timestamp": 1700000000, "media": [],
	}
	_persistence.removed_id = id
	if committed_first:
		_commit(item)
		await _frames(2)
	_transport.send_delivery(id, "sent", "OK")
	_transport.send_receipt(id, _receipt(id, uuid, index))
	await _frames(2)
	if not committed_first:
		_commit(item)
		await _frames(2)
	_check(not _chat._timeline.has_message(id), "committed removes local echo: " + suffix)
	var message := _chat._timeline.get_message(uuid)
	_eq(message.get("id_source", ""), "server", "committed row has server identity: " + suffix)
	_eq(message.get("index", -1), index, "committed index survives ACK order: " + suffix)
	_eq(message.get("history_epoch", ""), "epoch-1", "committed epoch survives ACK order: " + suffix)
	_eq(message.get("text", ""), "committed " + suffix, "committed content: " + suffix)
	_eq(_count_id(uuid), 1, "one committed row after reconciliation: " + suffix)
	_commit(item)
	await _frames(2)
	_eq(_count_id(uuid), 1, "duplicate committed event is idempotent: " + suffix)


func _commit(item: Dictionary) -> void:
	_transport.push_event("message.committed", {"history_epoch": "epoch-1", "item": item})


func _processing_failures() -> void:
	var id: String = await _send("processing failure by uuid")
	_transport.send_receipt(id, _receipt(id, "server-failed", 14))
	_transport.send_processing_failed({"message_uuid": "server-failed", "code": "MODEL_BUSY"})
	await _frames(2)
	var message := _chat._timeline.get_message(id)
	_eq(message.get("status", ""), "failed", "processing failure marks receipt-linked local row failed")
	_eq(message.get("code", ""), "MODEL_BUSY", "processing failure retains server error code")
	var other: String = await _send("processing failure by request id")
	_transport.send_receipt(other, _receipt(other, "server-other", 15))
	_transport.send_processing_failed({"client_request_id": other, "code": "MODEL_TIMEOUT"})
	await _frames(2)
	_eq(_chat._timeline.get_message(other).get("status", ""), "failed", "request id fallback marks failed")
	_eq(_chat._timeline.get_message(other).get("code", ""), "MODEL_TIMEOUT", "request id fallback code")
	var before: Array[Dictionary] = _chat.get_messages()
	_transport.send_processing_failed({"message_uuid": "absent-uuid", "code": "UNKNOWN_PROCESSING"})
	await _frames(2)
	_eq(_chat.get_state().get("code", ""), "UNKNOWN_PROCESSING", "unknown UUID reports system error")
	_eq(_chat.get_messages(), before, "unknown UUID does not mutate messages")


func _count_id(id: String) -> int:
	var count: int = 0
	for message: Dictionary in _chat.get_messages():
		if str(message.get("id", "")) == id:
			count += 1
	return count
