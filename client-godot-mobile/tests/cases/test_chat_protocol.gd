extends "res://tests/support/test_case.gd"

const Fixtures = preload("res://tests/support/test_fixtures.gd")
const ChatSocket = preload("res://src/network/chat_socket.gd")
const Defaults = preload("res://src/network/network_defaults.gd")
const HistoryApi = preload("res://src/history/history_api.gd")
const HttpClient = preload("res://src/network/http_client.gd")
const MockHttpServer = preload("res://tests/support/mock_http_server.gd")
const MockWebSocketServer = preload("res://tests/support/mock_websocket_server.gd")

var _ws_server: Node
var _ws_frames: Array[Dictionary] = []
var _ws_ready: Array[String] = []
var _ws_acks: Array[String] = []
var _ws_events: Array[String] = []


func case_name() -> String:
	return "chat_protocol"


func run() -> void:
	_test_envelope()
	_test_capabilities()
	_test_page_path()
	_test_identity_matches()
	_test_body_limit()
	_test_socket_reconnect_rules()
	await _test_large_http_response()
	await _test_socket_loopback()


func _test_envelope() -> void:
	var envelope := ChatSocket.make_envelope("user_text", {"message": "你好"}, "c-fixed")
	equal(str(envelope.get("type", "")), "user_text", "envelope type")
	equal(str(envelope.get("client_msg_id", "")), "c-fixed", "envelope keeps the id")
	equal(str(envelope.get("payload", {}).get("message", "")), "你好", "text payload key")
	check(int(envelope.get("ts", 0)) > 0, "envelope timestamp is milliseconds")
	check(envelope.has("reply_to"), "envelope always has reply_to")

	var generated := ChatSocket.make_envelope("hb_ping", {"ping_id": 7})
	var generated_id := str(generated.get("client_msg_id", ""))
	check(generated_id.begins_with("c-"), "generated id prefix")
	equal(generated_id.length(), 34, "16 random bytes hex encoded")


func _test_capabilities() -> void:
	var fixture: Variant = Fixtures.load_json("ws_frames.json")
	if not (fixture is Dictionary):
		check(false, "ws_frames.json fixture missing")
		return
	var capabilities: Dictionary = fixture.get("capabilities", {})
	array_equal(
		ChatSocket.CAPABILITIES,
		capabilities.get("client_advertised", []),
		"client advertises exactly the text capabilities"
	)
	for capability in capabilities.get("forbidden_for_text_client", []):
		check(
			not ChatSocket.CAPABILITIES.has(str(capability)),
			"text client must not fake %s" % str(capability)
		)
	var documented: Dictionary = {}
	for scenario in fixture.get("scenarios", []):
		for step in scenario.get("frames", []):
			var frame: Dictionary = step.get("frame", {})
			documented[str(frame.get("type", ""))] = true
	for required in [
		"system_ready", "user_auth", "auth_ok", "chat.ready", "user_text",
		"server_ack", "message.committed", "hb_ping", "hb_pong",
	]:
		check(documented.has(required), "fixture documents %s" % required)


func _test_page_path() -> void:
	var path := HistoryApi.build_page_path("char-1", "epoch-a", 9, -1, 30, "asc")
	equal(
		path,
		"/history?protocol_version=2&character_id=char-1&history_epoch=epoch-a"
		+ "&after_index=9&limit=30&direction=asc",
		"ascending catch-up path"
	)
	var bounded := HistoryApi.build_page_path("char 1", "epoch/a", 4, 9, 5, "desc")
	check(bounded.contains("character_id=char%201"), "character id is URI encoded")
	check(bounded.contains("history_epoch=epoch%2Fa"), "epoch is URI encoded")
	check(bounded.ends_with("&through_index=9"), "through index is appended last")


func _test_identity_matches() -> void:
	var fixture: Variant = Fixtures.load_json("history.json")
	if not (fixture is Dictionary):
		return
	for case in fixture.get("isolation_cases", []):
		var payload: Dictionary = case.get("payload", {})
		var identity: Dictionary = fixture.get("identity", {})
		var matches := HistoryApi.identity_matches(
			payload,
			str(identity.get("user_id", "")),
			str(identity.get("character_id", ""))
		)
		if str(case.get("kind", "")) == "page":
			check(matches, "page identity follows the bound account")
		else:
			equal(matches, false, "%s is isolated" % case.get("name", ""))


func _test_body_limit() -> void:
	check(
		Defaults.MAX_HTTP_BODY_BYTES >= 8 * 1024 * 1024,
		"history responses may exceed 64 KiB"
	)


func _test_socket_reconnect_rules() -> void:
	var transient := ChatSocket.new()
	transient._reconnect_enabled = true
	var transient_failures: Array[String] = []
	transient.auth_failed.connect(
		func(code: String, _detail: String) -> void: transient_failures.append(code)
	)
	transient._handle_frame(
		{"type": "auth_error", "payload": {"code": "AUTH_TIMEOUT", "message": "timeout"}}
	)
	equal(
		transient.state,
		ChatSocket.State.RECONNECTING,
		"auth timeout reconnects instead of ending the session"
	)
	check(transient.reconnect_attempt() > 0, "auth timeout schedules a reconnect")
	check(transient_failures.is_empty(), "auth timeout is not reported as a rejection")
	transient.free()

	var attempts := ChatSocket.new()
	attempts._reconnect_enabled = true
	attempts._handle_frame(
		{
			"type": "auth_error",
			"payload": {"code": "AUTH_ATTEMPTS_EXCEEDED", "message": "too many"},
		}
	)
	equal(
		attempts.state,
		ChatSocket.State.RECONNECTING,
		"auth attempt exhaustion reconnects"
	)
	attempts.free()

	var rejected := ChatSocket.new()
	var rejected_failures: Array[String] = []
	rejected.auth_failed.connect(
		func(code: String, _detail: String) -> void: rejected_failures.append(code)
	)
	rejected._handle_frame(
		{"type": "auth_error", "payload": {"code": "INVALID_TOKEN", "message": "bad"}}
	)
	equal(rejected.state, ChatSocket.State.CLOSED, "real auth rejection closes")
	array_equal(rejected_failures, ["INVALID_TOKEN"], "real rejection is reported")
	rejected.free()

	var pings := ChatSocket.new()
	pings._pending_pings = {1: 0}
	pings._open()
	check(pings._pending_pings.is_empty(), "a new physical connection clears old pings")
	pings.free()

	var reconnecting := ChatSocket.new()
	reconnecting._reconnect_enabled = true
	reconnecting._pending_pings = {1: 0}
	reconnecting._schedule_reconnect("TEST")
	check(reconnecting._pending_pings.is_empty(), "reconnect clears old heartbeat state")
	reconnecting.free()

	var heartbeat := ChatSocket.new()
	heartbeat._reconnect_enabled = true
	heartbeat._set_state(ChatSocket.State.READY)
	var now := Time.get_ticks_msec()
	heartbeat._last_rx_ms = now
	heartbeat._last_ping_ms = now
	heartbeat._pending_pings = {
		1: now - Defaults.HEARTBEAT_RESPONSE_TIMEOUT_MS - 1,
	}
	heartbeat._check_timeouts(now)
	equal(
		heartbeat.state,
		ChatSocket.State.RECONNECTING,
		"stale heartbeat reconnects instead of staying READY"
	)
	check(heartbeat._pending_pings.is_empty(), "heartbeat timeout clears pending pings")
	heartbeat.free()

	check(
		ChatSocket.is_permanent_auth_close(1008, ChatSocket.State.AUTHENTICATING),
		"1008 during authentication is a real rejection"
	)
	check(
		not ChatSocket.is_permanent_auth_close(1008, ChatSocket.State.READY),
		"1008 after READY is a transport reconnect"
	)


func _test_large_http_response() -> void:
	var root: Node = Engine.get_main_loop().root
	var server := MockHttpServer.new()
	root.add_child(server)
	check(server.start(), "large body mock listens on loopback")
	if server.port == 0:
		return
	var blob := "x".repeat(200 * 1024)
	server.handler = func(_request: Dictionary) -> Dictionary:
		return {
			"status": 200,
			"body": JSON.stringify({"ok": true, "data": {"blob": blob}}),
		}
	var http := HttpClient.new()
	root.add_child(http)
	var result: Dictionary = await http.request_json(
		"http://127.0.0.1:%d" % server.port, "/history/large", HTTPClient.METHOD_GET
	)
	check(bool(result.get("ok", false)), "a 200 KiB response is accepted")
	var data: Dictionary = result.get("data", {})
	var payload: Dictionary = data.get("data", {})
	equal(
		str(payload.get("blob", "")).length(),
		blob.length(),
		"large response body is not truncated at 64 KiB"
	)
	http.queue_free()
	server.stop()
	server.queue_free()
	await Engine.get_main_loop().process_frame


func _test_socket_loopback() -> void:
	var root: Node = Engine.get_main_loop().root
	var server := MockWebSocketServer.new()
	root.add_child(server)
	check(server.start(), "websocket mock listens on loopback")
	if server.port == 0:
		return
	_ws_server = server
	server.frame_received.connect(_on_ws_frame)
	var socket := ChatSocket.new()
	root.add_child(socket)
	socket.session_ready.connect(
		func(character: String, _interaction: String) -> void: _ws_ready.append(character)
	)
	socket.ack_received.connect(
		func(client_msg_id: String, _payload: Dictionary) -> void:
			_ws_acks.append(client_msg_id)
	)
	socket.protocol_event.connect(
		func(type: String, _payload: Dictionary) -> void: _ws_events.append(type)
	)
	socket.connect_with(
		"http://127.0.0.1:%d" % server.port, "alice", "message-token", "character-a"
	)
	check(await _wait_for(func() -> bool: return _ws_ready.size() >= 1), "handshake completes")
	check(socket.is_ready(), "socket reaches READY after the real handshake")
	equal(_ws_ready[0], "character-a", "ready carries the expected character")

	var sent: Dictionary = socket.send_text("你好")
	check(bool(sent.get("ok", false)), "text frame is accepted while READY")
	var sent_id := str(sent.get("client_msg_id", ""))
	check(
		await _wait_for(func() -> bool: return _has_frame("user_text")),
		"mock server receives the text frame"
	)
	server.send_json(
		{"type": "server_ack", "reply_to": sent_id, "payload": {"ok": true, "message_id": "m1"}}
	)
	check(
		await _wait_for(func() -> bool: return _ws_acks.size() >= 1),
		"ACK wakes the pending message"
	)
	equal(_ws_acks[0], sent_id, "ACK matches the client message id")
	server.send_json({"type": "history_append", "payload": {"message_id": "m1"}})
	check(
		await _wait_for(func() -> bool: return _ws_events.has("history_append")),
		"protocol events are delivered from the real socket"
	)

	server.drop_client()
	check(
		await _wait_for(func() -> bool: return _ws_ready.size() >= 2),
		"transport drop reconnects and authenticates again"
	)
	equal(socket.reconnect_attempt(), 0, "successful reconnect resets the attempt counter")
	equal(_ws_ready[1], "character-a", "reconnected session is READY")

	var large_text := "x".repeat(200 * 1024)
	server.send_json({"type": "history.batch", "payload": {"blob": large_text}})
	check(
		await _wait_for(func() -> bool: return _ws_events.has("history.batch")),
		"inbound frames larger than 64 KiB reach the session"
	)

	socket.disconnect_socket()
	socket.queue_free()
	server.stop()
	server.queue_free()
	_ws_server = null
	await Engine.get_main_loop().process_frame


func _on_ws_frame(type: String, payload: Dictionary, client_msg_id: String) -> void:
	_ws_frames.append({"type": type, "payload": payload, "client_msg_id": client_msg_id})
	if type == "user_auth":
		_ws_server.send_json({"type": "auth_ok", "payload": {}})
		_ws_server.send_json(
			{
				"type": "chat.ready",
				"payload": {
					"schema_version": 1,
					"character_id": "character-a",
					"interaction_id": "interaction-1",
				},
			}
		)


func _has_frame(type: String) -> bool:
	for frame in _ws_frames:
		if str(frame.get("type", "")) == type:
			return true
	return false


func _wait_for(predicate: Callable, timeout_ms: int = 5000) -> bool:
	var deadline := Time.get_ticks_msec() + timeout_ms
	while Time.get_ticks_msec() < deadline:
		if bool(predicate.call()):
			return true
		await Engine.get_main_loop().process_frame
	return bool(predicate.call())
