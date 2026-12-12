extends "res://tests/support/test_harness.gd"

const Delivery = preload("res://src/session/message_delivery.gd")


func _run_all() -> void:
	_eq(Delivery.get_delivery_state("sent"), "sent", "sent remains sent")
	for status: String in ["failed", "uncertain"]:
		_eq(Delivery.get_delivery_state(status), "failed", "%s folds to failed" % status)
	for status: String in ["", "queued", "pending", "sending", "waiting_history", "unknown"]:
		_eq(Delivery.get_delivery_state(status), "sending", "%s folds to sending" % status)
	_eq(Delivery.create_entry_from_message({"type": "text", "text": "hello"}),
		{"event": "user_text", "payload": {"message": "hello"}}, "text wire entry")
	_eq(Delivery.create_entry_from_message({}),
		{"event": "user_text", "payload": {"message": ""}}, "missing fields use text defaults")
	_eq(Delivery.create_entry_from_message({"text": 42}).get("payload", {}),
		{"message": "42"}, "text is converted to a string")
	for kind: String in ["image", "audio", "call"]:
		_eq(Delivery.create_entry_from_message({"type": kind, "text": "ignored"}), {},
			"non-text cannot create a user_text entry")
