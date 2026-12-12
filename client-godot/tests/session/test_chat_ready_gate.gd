extends "res://tests/support/test_harness.gd"

const Transport = preload("res://src/network/websocket_transport.gd")
const TransportFake = preload("res://tests/support/fake_transport.gd")
const Defaults = preload("res://src/network/network_defaults.gd")
const Log = preload("res://src/logging/client_log.gd")


func _run_all() -> void:
	var logger: Log = Log.new("user://logs-test")
	await _real_ready_and_backoff(logger)
	await _close_codes()
	logger.finish()


func _real_ready_and_backoff(logger: Log) -> void:
	var transport: Transport = Transport.new(func() -> int: return 100, logger)
	root.add_child(transport)
	await _frames(1)
	transport.set_process(false)
	transport._session = {"character_id": "test-character"}
	transport._set_state(Transport.Phase.AUTHENTICATING, "")
	var generation: int = transport._connection_generation
	transport._handle_event({"type": "auth_ok", "payload": {}}, 100, generation)
	_eq(str(transport.get_state().get("phase", "")), "initializing", "auth_ok alone is not ready")
	_eq(transport.send_event("user_typing", {}, false), "", "volatile event blocked before ready")
	_eq(transport.send_event("user_text", {}, true, false, "durable"), "durable", "durable queued")
	_eq(transport._outbox.take_ready(100, false).size(), 0, "queued event not sent before ready")
	var ready: Dictionary = {"type": "chat.ready", "payload": {
		"schema_version": 1, "character_id": "test-character", "interaction_id": "current",
	}}
	transport._close_socket()
	transport._handle_event(ready, 100, generation)
	_eq(str(transport.get_state().get("phase", "")), "initializing", "old generation ready discarded")
	transport._handle_event(ready, 100, transport._connection_generation)
	_eq(str(transport.get_state().get("phase", "")), "ready", "current ready accepted")
	_eq(transport._outbox.take_ready(100, true).size(), 1, "ready releases queued event")
	for attempt: int in range(12):
		transport._disconnect(100, "CONNECTION_LOST")
		var delay: int = transport._next_connect - 100
		var expected: int = mini(Defaults.RECONNECT_BASE_DELAY_MS * (1 << mini(attempt, 4)),
			Defaults.RECONNECT_MAX_DELAY_MS)
		_eq(delay, expected, "backoff attempt %d" % attempt)
		_check(delay <= Defaults.RECONNECT_MAX_DELAY_MS, "backoff stays below maximum")
		_eq(str(transport.get_state().get("phase", "")), "reconnecting", "reconnect state")
	_eq(transport._next_connect - 100, Defaults.RECONNECT_MAX_DELAY_MS, "backoff reaches cap")
	transport.queue_free()
	await _frames(2)


func _close_codes() -> void:
	var transport: TransportFake = TransportFake.new()
	root.add_child(transport)
	await _frames(1)
	transport.start({"server": "http://127.0.0.1", "username": "test"})
	transport.accept_connection(true, false)
	_eq(str(transport.get_state().get("phase", "")), "initializing", "fake auth without ready")
	transport.disconnect_with(1013)
	_eq(transport.get_state(), {"phase": "reconnecting", "code": "SYSTEM_RUNTIME_NOT_READY"}, "1013")
	transport.retry_connection()
	transport.set_phase("authenticating")
	transport.disconnect_with(1008)
	_eq(transport.get_state(), {"phase": "auth_rejected", "code": "AUTH_REJECTED"}, "1008")
	_check(transport.call_log.has("retry"), "temporary rejection permits retry")
	_eq(transport.send_event("user_text", {}, true), "", "rejected auth blocks durable events")
	transport.queue_free()
	await _frames(2)
