extends Node
## Text-only /chat_ws state machine.
##
## Declares exactly the capability this client implements (`negative_ack_v1`).
## It never advertises `chat_playback_v1` and never sends playback receipts, so
## the server cannot mistake the text client for an audio-capable session.

signal state_changed(state: int)
signal session_ready(character_id: String, interaction_id: String)
signal auth_failed(code: String, detail: String)
signal ack_received(client_msg_id: String, payload: Dictionary)
signal send_failed(client_msg_id: String, code: String, detail: String)
signal protocol_event(type: String, payload: Dictionary)

enum State { IDLE, CONNECTING, AUTHENTICATING, INITIALIZING, READY, RECONNECTING, CLOSED }

const Defaults = preload("res://src/network/network_defaults.gd")
const ServerAddress = preload("res://src/config/server_address.gd")
const CAPABILITIES := ["negative_ack_v1"]
const TRANSIENT_AUTH_ERRORS := ["AUTH_TIMEOUT", "AUTH_ATTEMPTS_EXCEEDED"]
const AUTH_CLOSE_CODE := 1008
const STATE_NAMES := [
	"idle", "connecting", "authenticating", "initializing", "ready", "reconnecting", "closed",
]

var state := State.IDLE
var _peer: WebSocketPeer
var _server_url := ""
var _username := ""
var _token := ""
var _expected_character := ""
var _reconnect_enabled := false
var _intentional_close := false
var _reconnect_attempt := 0
var _reconnect_at_ms := 0
var _opened_at_ms := 0
var _last_rx_ms := 0
var _last_ping_ms := 0
var _ping_counter := 0
var _pending_pings := {}
var _pending_acks := {}


func connect_with(
	server_address: String,
	username: String,
	message_token: String,
	expected_character: String = ""
) -> void:
	_shutdown_peer()
	_server_url = server_address
	_username = username
	_token = message_token
	_expected_character = expected_character
	_reconnect_enabled = true
	_intentional_close = false
	_reconnect_attempt = 0
	_pending_acks.clear()
	_pending_pings.clear()
	_open()


func disconnect_socket() -> void:
	_reconnect_enabled = false
	_intentional_close = true
	_pending_acks.clear()
	_pending_pings.clear()
	_shutdown_peer()
	_set_state(State.CLOSED)


func is_ready() -> bool:
	return state == State.READY


func reconnect_attempt() -> int:
	return _reconnect_attempt


func send_text(text: String) -> Dictionary:
	if state != State.READY:
		return {"ok": false, "code": "NOT_READY", "detail": "尚未连接服务器"}
	var value := text.strip_edges()
	if value.is_empty():
		return {"ok": false, "code": "INVALID_INPUT", "detail": "消息不能为空"}
	if value.length() > Defaults.MAX_TEXT_LENGTH:
		return {"ok": false, "code": "TEXT_TOO_LONG", "detail": "消息过长"}
	var client_msg_id := "c-" + Crypto.new().generate_random_bytes(
		Defaults.CLIENT_MSG_ID_BYTES
	).hex_encode()
	var payload := {"message": value}
	var error := _send_json("user_text", payload, client_msg_id)
	if error != OK:
		_schedule_reconnect("SEND_FAILED")
		return {"ok": false, "code": "SEND_FAILED", "detail": "发送失败"}
	_pending_acks[client_msg_id] = {
		"text": value,
		"sent_at_ms": Time.get_ticks_msec(),
	}
	return {"ok": true, "client_msg_id": client_msg_id, "text": value}


func _open() -> void:
	# Every physical connection starts a new heartbeat cycle. Keeping pings from
	# the previous socket would make the new READY state time out immediately.
	_pending_pings.clear()
	var url := ServerAddress.websocket_address(_server_url)
	if url.is_empty():
		_reconnect_enabled = false
		_set_state(State.CLOSED)
		auth_failed.emit("INVALID_ADDRESS", "服务器地址无效")
		return
	var peer := WebSocketPeer.new()
	# The desktop client raises both packet ceilings; Godot's 64 KiB default
	# would drop history catch-up frames that carry long text.
	peer.inbound_buffer_size = Defaults.MAX_HTTP_BODY_BYTES
	peer.outbound_buffer_size = Defaults.MAX_HTTP_BODY_BYTES
	var error := peer.connect_to_url(url)
	if error != OK:
		peer = null
		_schedule_reconnect("CONNECT_FAILED")
		return
	_peer = peer
	_opened_at_ms = Time.get_ticks_msec()
	_last_rx_ms = _opened_at_ms
	_last_ping_ms = _opened_at_ms
	_set_state(State.CONNECTING)


func _process(_delta: float) -> void:
	var now := Time.get_ticks_msec()
	_expire_pending_acks(now)
	if _peer == null:
		if state == State.RECONNECTING and _reconnect_enabled and now >= _reconnect_at_ms:
			_open()
		return
	_peer.poll()
	var ready_state := _peer.get_ready_state()
	if ready_state == WebSocketPeer.STATE_OPEN:
		if state == State.CONNECTING:
			_send_auth()
		_drain_packets(now)
		_check_timeouts(now)
	elif ready_state == WebSocketPeer.STATE_CLOSED:
		_handle_closed()
	else:
		_check_timeouts(now)


func _drain_packets(now: int) -> void:
	while _peer != null and _peer.get_available_packet_count() > 0:
		var raw := _peer.get_packet()
		_last_rx_ms = now
		var parsed: Variant = JSON.parse_string(raw.get_string_from_utf8())
		if parsed is Dictionary:
			_handle_frame(parsed)


func _handle_frame(frame: Dictionary) -> void:
	var type := str(frame.get("type", ""))
	var payload: Dictionary = (
		frame.get("payload", {}) if frame.get("payload", {}) is Dictionary else {}
	)
	var reply_to := str(frame.get("reply_to", ""))
	match type:
		"system_ready":
			pass
		"auth_ok":
			if state == State.AUTHENTICATING:
				_set_state(State.INITIALIZING)
		"auth_error":
			var code := str(payload.get("code", "AUTH_REJECTED"))
			var message := str(payload.get("message", "认证失败"))
			if TRANSIENT_AUTH_ERRORS.has(code):
				_schedule_reconnect(code)
				return
			auth_failed.emit(code, message)
			_abort_auth()
		"chat.ready":
			_handle_ready(payload)
		"server_ack":
			_handle_ack(reply_to, payload)
		"hb_pong":
			_pending_pings.erase(int(payload.get("ping_id", -1)))
		_:
			protocol_event.emit(type, payload)


func _handle_ready(payload: Dictionary) -> void:
	if state != State.INITIALIZING:
		return
	if int(payload.get("schema_version", 0)) != 1:
		auth_failed.emit("UNSUPPORTED_PROTOCOL", "不支持的聊天协议版本")
		_abort_auth()
		return
	var character := str(payload.get("character_id", ""))
	var interaction := str(payload.get("interaction_id", ""))
	if character.is_empty() or interaction.is_empty():
		auth_failed.emit("INVALID_READY", "服务器未返回角色信息")
		_abort_auth()
		return
	if not _expected_character.is_empty() and character != _expected_character:
		auth_failed.emit("CHARACTER_MISMATCH", "服务器角色与请求不一致")
		_abort_auth()
		return
	_reconnect_attempt = 0
	_set_state(State.READY)
	session_ready.emit(character, interaction)


func _handle_ack(client_msg_id: String, payload: Dictionary) -> void:
	if client_msg_id.is_empty():
		return
	_pending_acks.erase(client_msg_id)
	ack_received.emit(client_msg_id, payload)


func _send_auth() -> void:
	_set_state(State.AUTHENTICATING)
	_opened_at_ms = Time.get_ticks_msec()
	_send_json("user_auth", {
		"username": _username,
		"token": _token,
		"capabilities": CAPABILITIES,
	})


static func make_envelope(
	type: String, payload: Dictionary, client_msg_id: String = ""
) -> Dictionary:
	return {
		"type": type,
		"payload": payload,
		"client_msg_id": (
			client_msg_id
			if not client_msg_id.is_empty()
			else "c-" + Crypto.new().generate_random_bytes(
				Defaults.CLIENT_MSG_ID_BYTES
			).hex_encode()
		),
		"ts": int(Time.get_unix_time_from_system() * 1000.0),
		"reply_to": null,
	}


func _send_json(type: String, payload: Dictionary, client_msg_id: String = "") -> int:
	if _peer == null:
		return ERR_UNAVAILABLE
	return _peer.send_text(JSON.stringify(make_envelope(type, payload, client_msg_id)))


func _check_timeouts(now: int) -> void:
	match state:
		State.CONNECTING:
			if now - _opened_at_ms > Defaults.CONNECT_TIMEOUT_MS:
				_schedule_reconnect("CONNECT_TIMEOUT")
		State.AUTHENTICATING:
			if now - _opened_at_ms > Defaults.AUTH_TIMEOUT_MS:
				_schedule_reconnect("AUTH_TIMEOUT")
		State.INITIALIZING:
			if now - _opened_at_ms > Defaults.AUTH_TIMEOUT_MS:
				_schedule_reconnect("READY_TIMEOUT")
		State.READY:
			if now - _last_rx_ms > Defaults.IDLE_TIMEOUT_MS:
				_schedule_reconnect("IDLE_TIMEOUT")
				return
			if now - _last_ping_ms >= Defaults.HEARTBEAT_INTERVAL_MS:
				_last_ping_ms = now
				_ping_counter += 1
				_pending_pings[_ping_counter] = now
				_send_json("hb_ping", {"ping_id": _ping_counter})
			for ping_id in _pending_pings.keys():
				if now - int(_pending_pings[ping_id]) > Defaults.HEARTBEAT_RESPONSE_TIMEOUT_MS:
					_schedule_reconnect("HEARTBEAT_TIMEOUT")
					return


func _expire_pending_acks(now: int) -> void:
	for client_msg_id in _pending_acks.keys():
		var entry: Dictionary = _pending_acks[client_msg_id]
		if now - int(entry.get("sent_at_ms", now)) > Defaults.PENDING_ACK_TIMEOUT_MS:
			_pending_acks.erase(client_msg_id)
			send_failed.emit(str(client_msg_id), "ACK_TIMEOUT", "未收到服务端确认")


func _handle_closed() -> void:
	var code := _peer.get_close_code() if _peer != null else 1006
	var reason := _peer.get_close_reason() if _peer != null else ""
	var permanent_auth_close := is_permanent_auth_close(code, state)
	_shutdown_peer()
	if _intentional_close:
		_set_state(State.CLOSED)
		return
	if permanent_auth_close:
		auth_failed.emit("AUTH_REJECTED", reason if not reason.is_empty() else "登录状态已失效")
		_reconnect_enabled = false
		_set_state(State.CLOSED)
		return
	_schedule_reconnect("CLOSED_%d" % code)


## A 1008 close is a real auth rejection only during the auth handshake. A
## close after READY is treated as a transport failure and reconnects.
static func is_permanent_auth_close(code: int, state_value: int) -> bool:
	return code == AUTH_CLOSE_CODE and (
		state_value == State.AUTHENTICATING or state_value == State.INITIALIZING
	)


func _abort_auth() -> void:
	_reconnect_enabled = false
	_intentional_close = true
	_shutdown_peer()
	_set_state(State.CLOSED)


func _schedule_reconnect(_reason: String) -> void:
	_pending_pings.clear()
	_shutdown_peer()
	if not _reconnect_enabled:
		_set_state(State.CLOSED)
		return
	_reconnect_attempt += 1
	var exponent := mini(_reconnect_attempt - 1, 8)
	var delay := mini(
		Defaults.RECONNECT_BASE_MS * (1 << exponent), Defaults.RECONNECT_MAX_MS
	)
	_reconnect_at_ms = Time.get_ticks_msec() + delay
	_set_state(State.RECONNECTING)


func _shutdown_peer() -> void:
	if _peer != null:
		if _peer.get_ready_state() != WebSocketPeer.STATE_CLOSED:
			_peer.close(1000, "client_shutdown")
		_peer = null


func _set_state(value: int) -> void:
	if state == value:
		return
	state = value
	state_changed.emit(value)


func state_name(value: int = -1) -> String:
	var current := state if value < 0 else value
	if current < 0 or current >= STATE_NAMES.size():
		return "unknown"
	return str(STATE_NAMES[current])
