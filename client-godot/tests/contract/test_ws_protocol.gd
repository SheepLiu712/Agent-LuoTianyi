extends "res://tests/support/test_harness.gd"
## 1008 可区分；Godot 4.7.1 底层把 1012/1013/1014 报为 1002，属已知引擎限制。
## L6 / 升级引擎时复核；1013 同时接受原生关闭码与受限引擎的协议错误映射。

const Transport = preload("res://src/network/websocket_transport.gd")
const ClientLog = preload("res://src/logging/client_log.gd")

var _base: String = ""
var _transport: Transport
var _logger: ClientLog
var _events: Array[Dictionary] = []
var _deliveries: Array[Dictionary] = []
var _receipts: Dictionary = {}
var _records: Array[Dictionary] = []
var _states: Array[String] = []


func _run_all() -> void:
	var websocket: String = OS.get_environment("GODOT_TEST_WS_SERVER")
	_base = OS.get_environment("GODOT_TEST_SERVER")
	if not websocket.begins_with("ws://127.0.0.1:") or not _base.begins_with("http://127.0.0.1:"):
		_fail("missing loopback fixture addresses")
		return
	_eq(websocket.replace("ws://", "http://"), _base, "same HTTP and WS fixture")
	_logger = ClientLog.new(_temp_dir("ws-contract"))
	_logger.set_debug_enabled(true)
	_logger.entry_added.connect(func(entry: Dictionary) -> void: _records.append(entry))
	_transport = Transport.new(Callable(), _logger)
	root.add_child(_transport)
	_transport.event_received.connect(func(event: Dictionary) -> void: _events.append(event))
	_transport.state_changed.connect(func(state: Dictionary) -> void: _states.append(str(state.get("phase", ""))))
	_transport.delivery_changed.connect(_delivery)
	_transport.receipt_received.connect(func(id: String, receipt: Dictionary) -> void: _receipts[id] = receipt)
	await _control("reset")
	await _start("normal")
	_check(_states.has("authenticating"), "socket authenticates")
	_check(_states.has("initializing"), "auth_ok precedes chat.ready")
	await _wait(func() -> bool: return _logged("hb_pong"), "heartbeat pong")
	_check(_logged("user_auth"), "real user_auth packet sent")
	_check(_logged("hb_ping"), "real heartbeat ping sent")
	await _message("normal", "normal-message", "message.committed")
	await _message("changed", "changed-message", "history.changed")
	await _message("processing_failed", "failed-message", "message.processing_failed")
	await _negative_ack()
	await _closed_1013()
	await _closed("close_1008", "auth_rejected", "AUTH_REJECTED", "1008")
	_transport.stop()
	_transport.queue_free()
	await _frames(2)
	await _playback()
	await _control("reset")
	_logger.finish()


func _playback() -> void:
	const Chat = preload("res://src/session/chat_session.gd")
	const Media = preload("res://src/media/reply_audio.gd")
	var factory = preload("res://src/platform/native_decoder_factory.gd").new()
	var media := Media.new(_logger, Callable(), null, factory)
	_transport = Transport.new(Callable(), _logger)
	var chat := Chat.new(_transport, _logger, media)
	root.add_child(chat)
	_transport.event_received.connect(func(event: Dictionary) -> void: _events.append(event))
	for mode in ["completed", "skipped", "stopped", "legacy"]:
		_events.clear()
		chat.set_auto_play(mode != "skipped")
		var scenario := "legacy_playback" if mode == "legacy" else "playback"
		await _control("config", {"ws_scenario": scenario, "ws_fragment_bytes": 0})
		_eq(chat.start(_session().merged({"user_id": "tester"})), OK, "connect for " + mode)
		await _wait(func() -> bool: return not chat.get_messages().is_empty(), "spoken message")
		if mode != "skipped":
			await _wait(func() -> bool: return media.get_state().is_playing, "playback starts")
			_check(_event("fixture.received").is_empty(), "no feedback at audio tail")
		if mode == "stopped":
			chat.stop_voice()
		if mode == "legacy":
			await _wait(func() -> bool: return not media.get_state().is_playing, "legacy audio ends")
			await create_timer(0.1).timeout
			_check(_event("fixture.received").is_empty(), "new connection did not negotiate feedback")
		else:
			await _wait(func() -> bool: return not _event("fixture.received").is_empty(), mode)
			var packet: Dictionary = _event("fixture.received").get("payload", {})
			_eq(packet.get("type"), "playback." + mode, "online playback outcome")
			_eq(packet.get("payload"), {"message_id": "spoken"}, "tail message identity")
			_check(not packet.has("client_msg_id"), "feedback needs no ACK")
			_check(not media.get_state().is_playing, "playback has ended")
		chat.stop()
	chat.queue_free()
	await _frames(2)


func _session() -> Dictionary:
	return {"server": _base, "username": "tester", "message_token": "fixture-message-token",
		"character_id": "luotianyi"}


func _start(scenario: String) -> void:
	_transport.stop()
	await _control("config", {"ws_scenario": scenario, "ws_fragment_bytes": 7})
	_eq(_transport.start(_session()), OK, "transport start " + scenario)
	await _wait(func() -> bool: return _transport.get_state().get("phase", "") == "ready", "chat.ready")


func _message(scenario: String, id: String, event_type: String) -> void:
	_events.clear()
	await _control("config", {"ws_scenario": scenario})
	_eq(_transport.send_event("user_text", {"message": "测试🌍", "client_request_id": id}, true, false, id),
		id, "wire message identity")
	await _wait(func() -> bool: return _event(event_type).size() > 0 and _receipts.has(id), event_type)
	await _wait(func() -> bool: return _delivered(id, "sent"), "ACK delivery")
	var receipt: Dictionary = _receipts.get(id, {})
	_eq(receipt.get("client_request_id", ""), id, "receipt request identity")
	_eq(receipt.get("duplicate", true), false, "new message receipt")
	_ne(receipt.get("message_uuid", ""), "", "receipt server UUID")
	_check(int(receipt.get("index", 0)) >= 4, "receipt server index")
	var event: Dictionary = _event(event_type)
	var payload: Dictionary = event.get("payload", {})
	if event_type == "message.committed":
		var item: Dictionary = payload.get("item", {})
		_eq(item.get("uuid", ""), receipt.get("message_uuid", ""), "committed and ACK agree")
		_eq(item.get("content", ""), "测试🌍", "fragmented UTF-8 WS payload")
	elif event_type == "history.changed":
		_eq(payload.get("history_epoch", ""), "fixture-epoch-2", "history changed epoch")
	else:
		_eq(payload.get("message_uuid", ""), receipt.get("message_uuid", ""), "failure identity")
		_eq(payload.get("code", ""), "FIXTURE_PROCESSING_FAILED", "processing failure code")
	_check(_event("server_ack").is_empty(), "ACK consumed by transport")


func _negative_ack() -> void:
	await _control("config", {"ws_scenario": "nack"})
	var id: String = _transport.send_event("user_text", {"message": "reject"}, true, false, "nack-message")
	_ne(id, "", "negative ACK message enqueued")
	await _wait(func() -> bool: return _delivered(id, "failed"), "negative ACK delivery")
	_check(not _receipts.has(id), "negative ACK emits no success receipt")
	for delivery: Dictionary in _deliveries:
		if delivery.get("id", "") == id and delivery.get("state", "") == "failed":
			_eq(delivery.get("code", ""), "FIXTURE_REJECTED", "negative ACK business code")
	_check(not _delivered(id, "sent"), "negative ACK never sent")


func _closed(scenario: String, phase: String, code: String, close_code: String) -> void:
	_transport.stop()
	_records.clear()
	await _control("config", {"ws_scenario": scenario})
	_eq(_transport.start(_session()), OK, "close scenario starts")
	await _wait(func() -> bool: return _transport.get_state().get("phase", "") == phase, "close " + close_code)
	_eq(_transport.get_state().get("code", ""), code, "close classification " + close_code)
	_check(JSON.stringify(_records).contains("close code " + close_code), "close code retained in diagnostic")
	_transport.stop()


func _closed_1013() -> void:
	_transport.stop()
	_records.clear()
	_states.clear()
	await _control("config", {"ws_scenario": "close_1013"})
	var close_code: int = await _raw_close_code()
	_check(close_code in [1013, 1002], "1013 peer reports native code or known engine mapping")
	_eq(_transport.start(_session()), OK, "1013 close scenario starts")
	await _wait(func() -> bool:
		return _transport.get_state().get("phase", "") in ["reconnecting", "auth_rejected"], "close 1013")
	var state: Dictionary = _transport.get_state()
	_eq(state.get("phase", ""), "reconnecting", "1013 must reconnect")
	_check(not _states.has("auth_rejected"), "1013 never rejects authentication")
	var expected_code: String = "SYSTEM_RUNTIME_NOT_READY" if close_code == 1013 else "CONNECTION_LOST"
	_eq(state.get("code", ""), expected_code, "1013 classification follows actual peer close code")
	_check(JSON.stringify(_records).contains("close code %d" % close_code), "1013 diagnostic retains peer code")
	print("INFO close_1013 WebSocketPeer close code=%d transport phase=%s code=%s" % [
		close_code, str(state.get("phase", "")), str(state.get("code", ""))])
	_transport.stop()


func _raw_close_code() -> int:
	var peer: WebSocketPeer = WebSocketPeer.new()
	var error: Error = peer.connect_to_url(_base.replace("http://", "ws://") + "/chat_ws")
	_eq(error, OK, "raw close peer connects")
	if error != OK:
		return -1
	var sent: bool = false
	var deadline: int = Time.get_ticks_msec() + 3000
	while peer.get_ready_state() != WebSocketPeer.STATE_CLOSED and Time.get_ticks_msec() < deadline:
		peer.poll()
		if peer.get_ready_state() == WebSocketPeer.STATE_OPEN and not sent:
			var session: Dictionary = _session()
			_eq(peer.send_text(JSON.stringify({"type": "user_auth", "payload": {
				"username": session.get("username", ""), "token": session.get("message_token", "")
			}})), OK, "raw close peer authenticates")
			sent = true
		await process_frame
	_check(sent, "raw close peer sent user_auth")
	_eq(peer.get_ready_state(), WebSocketPeer.STATE_CLOSED, "raw close peer receives close frame")
	var close_code: int = peer.get_close_code()
	peer.close()
	return close_code


func _event(kind: String) -> Dictionary:
	for event: Dictionary in _events:
		if event.get("type", "") == kind:
			return event
	return {}


func _delivery(id: String, state: String, code: String) -> void:
	_deliveries.append({"id": id, "state": state, "code": code})


func _delivered(id: String, state: String) -> bool:
	for delivery: Dictionary in _deliveries:
		if delivery.get("id", "") == id and delivery.get("state", "") == state:
			return true
	return false


func _logged(method: String) -> bool:
	for record: Dictionary in _records:
		if record.get("method", "") == method.to_upper():
			return true
	return false


func _wait(predicate: Callable, label: String) -> void:
	var deadline: int = Time.get_ticks_msec() + 3000
	while not bool(predicate.call()) and Time.get_ticks_msec() < deadline:
		await process_frame
	_check(bool(predicate.call()), "timed wait: " + label)


func _control(action: String, payload: Dictionary = {}) -> void:
	var http: HTTPRequest = HTTPRequest.new()
	http.timeout = 3.0
	root.add_child(http)
	var error: Error = http.request(_base + "/__fixture__/" + action,
		PackedStringArray(["Content-Type: application/json"]), HTTPClient.METHOD_POST, JSON.stringify(payload))
	_eq(error, OK, "fixture control starts")
	if error == OK:
		var response: Array[Variant] = await http.request_completed
		_eq(response[0], HTTPRequest.RESULT_SUCCESS, "fixture control completes")
		_eq(response[1], 200, "fixture control status")
	http.queue_free()
