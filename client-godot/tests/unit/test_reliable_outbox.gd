extends "res://tests/support/test_harness.gd"

const Outbox = preload("res://src/network/reliable_outbox.gd")

var _events: Array[Dictionary] = []
var _receipts: Array[Dictionary] = []


func _run_all() -> void:
	_test_serial_and_idempotent()
	_test_nack()
	_test_expiry_and_disconnect()


func _new_outbox() -> Outbox:
	var outbox: Outbox = Outbox.new()
	outbox.delivery_changed.connect(func(id: String, state: String, code: String) -> void:
		_events.append({"id": id, "state": state, "code": code}))
	outbox.receipt_received.connect(func(id: String, receipt: Dictionary) -> void:
		_receipts.append({"id": id, "receipt": receipt}))
	return outbox


func _test_serial_and_idempotent() -> void:
	var outbox: Outbox = _new_outbox()
	var payload: Dictionary = {"message": "first"}
	var first: String = outbox.enqueue("user_text", payload, true, 0, false, "first")
	_eq(first, "first", "explicit ID retained")
	var event_count: int = _events.size()
	_eq(outbox.enqueue("user_text", payload, true, 0, false, first), first, "same ID is idempotent")
	_eq(_events.size(), event_count, "idempotent enqueue emits no extra queued event")
	_eq(outbox.enqueue("user_text", {"message": "changed"}, true, 0, false, first), "", "ID conflict rejected")
	var second: String = outbox.enqueue("user_text", {"message": "second"}, true, 0, false, "second")
	outbox.acknowledge(second, {"ok": true}, 0)
	payload["message"] = "mutated"
	var packets: Array[Dictionary] = outbox.take_ready(0, true)
	_eq(packets.size(), 1, "only first durable packet released")
	if packets.size() == 1:
		_eq(packets[0].get("client_msg_id", ""), first, "first packet retains ID")
		_eq(packets[0].get("payload", {}), {"message": "first"}, "enqueue snapshots payload")
		_eq(packets[0].get("reply_to", "missing"), null, "outbound reply_to is null")
	_check(outbox.take_ready(1, true).is_empty(), "waiting durable blocks next packet")
	outbox.acknowledge(first, {"message_uuid": "server-id", "index": 7, "secret": "drop"}, 2)
	_eq(_events.back(), {"id": first, "state": "sent", "code": "OK"}, "legacy ACK succeeds")
	_eq(_receipts.back(), {"id": first, "receipt": {"message_uuid": "server-id", "index": 7}},
		"receipt filters private fields")
	var next: Array[Dictionary] = outbox.take_ready(2, true)
	_eq(next.size(), 1, "ACK unlocks next durable packet")
	if next.size() == 1:
		_eq(next[0].get("client_msg_id", ""), second, "unsent ACK did not remove second packet")
	outbox.acknowledge(second, {"ok": true}, 3)
	_check(outbox.take_ready(3, true).is_empty(), "successful packets are removed")


func _test_nack() -> void:
	var outbox: Outbox = _new_outbox()
	var id: String = outbox.enqueue("user_text", {}, true, 0, false, "retry")
	outbox.take_ready(0, true)
	var nack: Dictionary = {"ok": false, "retryable": true, "code": "BUSY"}
	outbox.acknowledge(id, nack, 1)
	_eq(_events.back(), {"id": id, "state": "queued", "code": "BUSY"}, "retryable NACK queues")
	var count: int = _events.size()
	outbox.acknowledge(id, nack, 500)
	_eq(_events.size(), count, "duplicate NACK during backoff is ignored")
	_check(outbox.take_ready(1000, true).is_empty(), "backoff not ready before deadline")
	_eq(outbox.take_ready(1001, true).size(), 1, "retry released at exact deadline")
	outbox.acknowledge(id, {"ok": false, "retryable": false, "code": "DENIED"}, 1002)
	_eq(_events.back(), {"id": id, "state": "failed", "code": "DENIED"}, "non-retryable NACK fails")
	_check(outbox.take_ready(5000, true).is_empty(), "failed packet removed")
	var strict: String = outbox.enqueue("user_text", {}, true, 6000, false, "strict")
	outbox.take_ready(6000, true)
	outbox.acknowledge(strict, {"ok": false, "retryable": "true"}, 6001)
	_eq(_events.back(), {"id": strict, "state": "failed", "code": "REJECTED"},
		"retryable requires JSON boolean")


func _test_expiry_and_disconnect() -> void:
	var outbox: Outbox = _new_outbox()
	var old: String = outbox.enqueue("user_text", {}, true, 0, false, "old")
	outbox.take_ready(0, true)
	outbox.acknowledge(old, {"ok": true}, 240000)
	_eq(_events.back(), {"id": old, "state": "uncertain", "code": "DELIVERY_UNCERTAIN"},
		"ACK at age boundary is uncertain")
	var volatile_id: String = outbox.enqueue("typing", {}, false, 0, false, "volatile")
	outbox.notify_disconnected(1)
	_eq(_events.back(), {"id": volatile_id, "state": "failed", "code": "DISCONNECTED"},
		"disconnect fails non-durable even before send")
	var durable: String = outbox.enqueue("user_text", {}, true, 10, false, "durable")
	outbox.take_ready(10, true)
	outbox.notify_disconnected(11)
	_eq(_events.back(), {"id": durable, "state": "queued", "code": "DISCONNECTED"},
		"disconnect retries durable packet")
	_check(outbox.take_ready(1011, false).is_empty(), "disconnected transport sends nothing")
	_eq(outbox.take_ready(1011, true).size(), 1, "durable retry resumes after reconnection")
	outbox.stop()
