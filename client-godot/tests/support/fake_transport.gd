extends "res://src/network/websocket_transport.gd"

var sent: Array[Dictionary] = []
var call_log: Array[String] = []
var _pending_ids: Array[String] = []
var _sequence: int = 0
var _reject_next_send: bool = false
var _send_failure: String = "SEND_REJECTED"


func _init() -> void:
	pass


func _process(_delta: float) -> void:
	pass


func _exit_tree() -> void:
	stop()


func start(session: Dictionary) -> Error:
	call_log.append("start")
	_session = session.duplicate(true)
	set_phase("connecting")
	return OK


func stop() -> void:
	call_log.append("stop")
	_session.clear()
	set_phase("idle")
	_finish_pending("TRANSPORT_STOPPED")
	_reject_next_send = false


func send_event(
	type: String,
	payload: Dictionary,
	durable: bool = false,
	parallel: bool = false,
	client_msg_id: String = ""
) -> String:
	call_log.append("send:" + type)
	if _reject_next_send:
		_reject_next_send = false
		_state["code"] = _send_failure
		return ""
	var phase: String = str(_state.get("phase", "idle"))
	if phase in ["idle", "auth_rejected", "auth_config_error"]:
		return ""
	if not durable and phase != "ready":
		return ""
	var wire_id: String = client_msg_id if not client_msg_id.is_empty() else "wire_%d" % (_sequence + 1)
	_record_send(type, payload, wire_id, durable, parallel)
	if not _pending_ids.has(wire_id):
		_pending_ids.append(wire_id)
	return wire_id


func send_direct(type: String, payload: Dictionary) -> bool:
	call_log.append("send_direct:" + type)
	if str(_state.get("phase", "idle")) != "ready":
		return false
	_record_send(type, payload, "", false, false)
	return true


func get_state() -> Dictionary:
	return _state.duplicate(true)


func cancel_connection() -> void:
	call_log.append("cancel")
	set_phase("idle", "CANCELLED")
	_finish_pending("CANCELLED")


func retry_connection() -> void:
	call_log.append("retry")
	if not _session.is_empty():
		set_phase("connecting")


func set_phase(phase: String, code: String = "") -> void:
	_state = {"phase": phase, "code": code}
	state_changed.emit(get_state())


func accept_connection(auth_ok: bool = true, ready: bool = true, playback: bool = false) -> void:
	_playback_enabled = playback and auth_ok
	set_phase("authenticating")
	if not auth_ok:
		return
	push_event("auth_ok", {})
	set_phase("initializing")
	if not ready:
		return
	set_phase("ready")
	push_event("chat.ready", {
		"schema_version": CHAT_READY_SCHEMA_VERSION,
		"character_id": str(_session.get("character_id", Character.DEFAULT_ID)),
		"interaction_id": "fake_interaction",
	})


func push_event(type: String, payload: Dictionary, timestamp: Variant = null) -> void:
	event_received.emit({
		"type": type,
		"payload": payload.duplicate(true),
		"timestamp": timestamp,
		"ts": timestamp,
	})


func push_agent_reply(reply_id: String, text: String, opts: Dictionary = {}) -> void:
	var payload: Dictionary = opts.duplicate(true)
	payload["uuid"] = reply_id
	payload["text"] = text
	payload["is_final_package"] = bool(opts.get("is_final_package", opts.get("final", true)))
	payload["is_ephemeral"] = bool(opts.get("is_ephemeral", opts.get("ephemeral", false)))
	push_event("agent_message", payload, opts.get("timestamp", opts.get("ts", null)))


func send_receipt(wire_id: String, receipt: Dictionary) -> void:
	receipt_received.emit(wire_id, receipt.duplicate(true))


func send_delivery(wire_id: String, status: String, code: String = "") -> void:
	if status in ["sent", "failed", "uncertain"]:
		_pending_ids.erase(wire_id)
	delivery_changed.emit(wire_id, status, code)


func send_committed(item: Dictionary) -> void:
	push_event("message.committed", {"item": item.duplicate(true)})


func send_processing_failed(payload: Dictionary) -> void:
	push_event("message.processing_failed", payload)


func disconnect_with(code: int, reason: String = "") -> void:
	call_log.append("disconnect:%d:%s" % [code, _close_detail(code, reason)])
	if code == WS_CLOSE_POLICY_VIOLATION and str(_state.get("phase", "")) == "authenticating":
		_session.clear()
		set_phase("auth_rejected", "AUTH_REJECTED")
		_finish_pending("AUTH_REJECTED")
		system_error_reported.emit("AUTH_REJECTED")
		return
	var next_code: String = "SYSTEM_RUNTIME_NOT_READY" if code == WS_CLOSE_TRY_AGAIN_LATER else "CONNECTION_LOST"
	set_phase("reconnecting", next_code)
	for wire_id: String in _pending_ids.duplicate():
		if not _is_durable(wire_id):
			send_delivery(wire_id, "failed", "DISCONNECTED")


func fail_next_send(reason: String = "SEND_REJECTED") -> void:
	_reject_next_send = true
	_send_failure = reason


func pending_wire_ids() -> Array[String]:
	return _pending_ids.duplicate()


func emit_audio_error(reply_id: String, code: String) -> void:
	push_agent_reply(reply_id, "", {"audio_error": true, "error_code": code})


func _record_send(type: String, payload: Dictionary, wire_id: String, durable: bool, parallel: bool) -> void:
	_sequence += 1
	sent.append({
		"seq": _sequence,
		"type": type,
		"payload": payload.duplicate(true),
		"wire_id": wire_id,
		"durable": durable,
		"parallel": parallel,
	})


func _finish_pending(code: String) -> void:
	var pending: Array[String] = pending_wire_ids()
	_pending_ids.clear()
	for wire_id: String in pending:
		delivery_changed.emit(wire_id, "failed", code)


func _is_durable(wire_id: String) -> bool:
	for index: int in range(sent.size() - 1, -1, -1):
		var entry: Dictionary = sent[index]
		if str(entry.get("wire_id", "")) == wire_id:
			return bool(entry.get("durable", false))
	return false
