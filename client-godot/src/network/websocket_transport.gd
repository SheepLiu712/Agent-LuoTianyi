extends Node
const Character = preload("res://src/domain/character.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const Schema = preload("res://src/logging/log_schema.gd")
const Events = preload("res://src/logging/log_events.gd")
const Defaults = preload("res://src/network/network_defaults.gd")
signal state_changed(state: Dictionary)
signal delivery_changed(id: String, state: String, code: String)
signal receipt_received(id: String, receipt: Dictionary)
signal event_received(event: Dictionary)
signal system_error(code: String)
const Outbox = preload("res://src/network/reliable_outbox.gd")
const MAX_PACKET := 8 * 1024 * 1024
const TEMPORARY_AUTH := ["AUTH_ATTEMPTS_EXCEEDED", "AUTH_TIMEOUT", "AUTH_UNAVAILABLE", "SYSTEM_RUNTIME_NOT_READY"]
const CONFIG_AUTH := ["MISSING_AUTH_FIELDS"]
var _clock: Callable
var _outbox = Outbox.new()
var _peer: WebSocketPeer
var _session: Dictionary = {}
var _state := {"phase":"idle", "code":""}
var _fingerprint := ""
var _rejected := ""
var _rejected_code := ""
var _deadline := 0
var _next_connect := 0
var _reconnect_attempt := 0
var _next_heartbeat := 0
var _ping_id := 0
var _ping_sent_at := -1
var _last_rx := 0
var _logger: RefCounted
var _connect_started := 0
var _connect_trace := ""
var _audio_frames := 0
var _audio_bytes := 0
var _audio_started := -1
var _connection_generation: int = 0
var _interaction_id: String = ""

func _init(clock: Callable, logger: RefCounted) -> void:
	_clock = clock if clock.is_valid() else Time.get_ticks_msec
	_logger = logger
	_outbox.delivery_changed.connect(func(id, state, code): delivery_changed.emit(id, state, code))
	_outbox.receipt_received.connect(func(id, receipt): receipt_received.emit(id, receipt))

func start(session: Dictionary) -> Error:
	for field in ["server", "username", "message_token"]:
		if not session.get(field) is String or session[field].is_empty():
			return ERR_INVALID_PARAMETER
	var base := ServerAddress.normalize(session.server)
	if base.is_empty() or not is_inside_tree():
		return ERR_INVALID_PARAMETER
	if not ServerAddress.allows_insecure(base):
		_logger.record_as("network", "network_ws_auth", {"action":"connect", "outcome":"denied",
			"reason_code":"INSECURE_SERVER", "code":"INSECURE_SERVER",
			"subject":Schema.hash_subject(base, str(session.username)), "channel":"ws",
			"route":"/chat_ws", "duration_ms":0})
		return ERR_INVALID_PARAMETER
	var fingerprint := JSON.stringify([base, session.username, session.message_token]).sha256_text()
	stop()
	if fingerprint == _rejected:
		_logger.record_as("network", "network_ws_auth", {"action":"auth", "outcome":"denied",
			"reason_code":_rejected_code, "code":_rejected_code,
			"subject":Schema.hash_subject(base, str(session.username)), "channel":"ws",
			"route":"/chat_ws", "duration_ms":0, "trace_id":Schema.new_trace_id("ws")})
		_set_state("auth_rejected", _rejected_code)
		return ERR_UNAUTHORIZED
	_rejected = ""
	_rejected_code = ""
	_session = {"server":base, "username":session.username, "message_token":session.message_token,
		"character_id":session.get("character_id", Character.DEFAULT_ID)}
	_fingerprint = fingerprint
	_reconnect_attempt = 0
	_connect_started = Time.get_ticks_usec()
	_connect_trace = Schema.new_trace_id("ws")
	_connect_socket(_clock.call())
	return OK

func send_event(type: String, payload: Dictionary, durable: bool = false, parallel: bool = false,
		client_msg_id: String = "") -> String:
	if _state.phase in ["idle", "auth_rejected", "auth_config_error"]:
		return ""
	if not durable and _state.phase != "ready":
		return ""
	return _outbox.enqueue(type, payload, durable, _clock.call(), parallel, client_msg_id)

## 不进可靠发送队列、不等 server_ack 的直接发送，用于服务端不回确认的事件（如 llm_response）。
## 连接未就绪时直接丢弃并返回 false：不排队，也不会在重连后补发。
func send_direct(type: String, payload: Dictionary) -> bool:
	if _state.phase != "ready" or _peer == null:
		# 断线时丢弃是预期行为；流式分片可能很多，按 DEBUG 记录，避免刷屏。
		Events.ws(_logger, _connect_trace, "send", type, "cancelled", 0, 0, "DISCONNECTED",
			"connection not ready (%s); %s dropped without queueing" % [str(_state.phase), type], "DEBUG")
		return false
	var encoded := JSON.stringify({"type":type, "payload":payload, "ts":int(Time.get_unix_time_from_system() * 1000)})
	if encoded.to_utf8_buffer().size() > MAX_PACKET:
		_log_ws("send", type, "failure", 0, encoded.length(), "SEND_REJECTED", "packet exceeds the 8 MiB limit")
		return false
	var error := _peer.send_text(encoded)
	if error != OK:
		_disconnect(_clock.call(), "SEND_FAILED", Events.request_error_detail(error))
		return false
	_log_ws("send", type, "success", 0, encoded.length())
	return true

func get_state() -> Dictionary:
	return _state.duplicate()

func stop() -> void:
	_flush_audio_access()
	_close_socket()
	_session.clear()
	_fingerprint = ""
	_set_state("idle", "")
	_outbox.stop()

func cancel_connection() -> void:
	_flush_audio_access()
	_close_socket()
	_set_state("idle", "CANCELLED")
	_outbox.stop("CANCELLED")

func retry_connection() -> void:
	if _session.is_empty():
		return
	var now: int = _clock.call()
	_close_socket()
	_outbox.disconnected(now)
	_reconnect_attempt = 0
	_connect_started = Time.get_ticks_usec()
	_connect_trace = Schema.new_trace_id("ws")
	_connect_socket(now)

func _process(_delta: float) -> void:
	var now: int = _clock.call()
	_tick_reconnect(now)
	if _peer != null:
		_poll_socket(now)
	_tick_deadline(now)
	_tick_heartbeat(now)
	_send_pending(now)
	_tick_audio_flush(now)

func _tick_reconnect(now: int) -> void:
	if _state.phase == "reconnecting" and now >= _next_connect:
		_connect_socket(now)

func _tick_deadline(now: int) -> void:
	if _state.phase in ["connecting", "authenticating", "initializing"] and now >= _deadline:
		var code := "CONNECT_TIMEOUT"
		var detail := "WebSocket connect deadline exceeded"
		if _state.phase == "authenticating":
			code = "AUTH_TIMEOUT"
			detail = "WebSocket auth deadline exceeded"
		elif _state.phase == "initializing":
			code = "CHAT_READY_TIMEOUT"
			detail = "chat.ready deadline exceeded"
		_disconnect(now, code, detail)

func _tick_heartbeat(now: int) -> void:
	if _state.phase != "ready":
		return
	# TCP 半开时 WebSocketPeer 仍会报 OPEN；只发不收会让连接永远停在 ready。
	if _ping_sent_at >= 0 and now - _ping_sent_at >= Defaults.effective_timeout_ms(15000):
		_disconnect(now, "HEARTBEAT_TIMEOUT", "heartbeat response deadline exceeded")
		return
	if now - _last_rx >= Defaults.effective_timeout_ms(35000):
		_disconnect(now, "HEARTBEAT_TIMEOUT", "socket traffic deadline exceeded")
		return
	if now >= _next_heartbeat:
		_ping_id += 1
		_next_heartbeat = now + 10000
		_ping_sent_at = now
		_send_control("hb_ping", {"ping_id":_ping_id}, now)

func _tick_audio_flush(now: int) -> void:
	if _audio_started >= 0 and now - _audio_started >= 30000:
		_flush_audio_access()
func _connect_socket(now: int) -> void:
	_close_socket()
	_peer = WebSocketPeer.new()
	_peer.inbound_buffer_size = MAX_PACKET
	_peer.outbound_buffer_size = MAX_PACKET
	_peer.max_queued_packets = 64
	var base: String = _session.server
	var url := ("wss://" + base.substr(8) if base.begins_with("https://") else "ws://" + base.substr(7)) + "/chat_ws"
	_deadline = now + Defaults.effective_timeout_ms(8000)
	_ping_id = 0
	_ping_sent_at = -1
	_last_rx = now
	_set_state("connecting", "")
	if _peer.connect_to_url(url) != OK:
		_disconnect(now, "CONNECTION_FAILED", "WebSocketPeer.connect_to_url failed")

func _handle_event(event: Dictionary, now: int, generation: int = -1) -> void:
	if generation >= 0 and generation != _connection_generation:
		return
	if _state.phase in ["idle", "reconnecting", "auth_rejected", "auth_config_error"]:
		return
	if event.type == "chat.ready":
		_handle_chat_ready(event.payload, now)
		return
	if event.type == "auth_ok":
		_handle_auth_ok(now)
		return
	_handle_control_event(event, now)

func _handle_control_event(event: Dictionary, now: int) -> void:
	if event.type == "auth_error":
		if _state.phase == "authenticating":
			_handle_auth_error(event, now)
		return
	# 限流、系统未就绪等错误不是凭据失败，不能写永久黑名单。
	if event.type == "error" and _state.phase in ["authenticating", "initializing"]:
		_disconnect(now, _error_code(event.payload, "AUTH_UNAVAILABLE"), _payload_detail(event.payload))
		return
	if event.type == "hb_pong":
		_ping_sent_at = -1
		_last_rx = now
		return
	if event.type == "system_ready":
		return
	if event.type == "system_not_ready":
		_disconnect(now, "SYSTEM_RUNTIME_NOT_READY", _payload_detail(event.payload))
		return
	if _state.phase != "ready":
		return
	_dispatch_event(event, now)

func _handle_auth_ok(now: int) -> void:
	if _state.phase != "authenticating":
		return
	_last_rx = now
	_deadline = now + Defaults.effective_timeout_ms(15000)
	_set_state("initializing", "")
	_log_ws("connect", "auth_ok", "success", int((Time.get_ticks_usec() - _connect_started) / 1000), 0)

func _handle_chat_ready(payload: Dictionary, now: int) -> void:
	if _state.phase != "initializing" or not _valid_chat_ready(payload):
		return
	_interaction_id = payload.interaction_id
	_reconnect_attempt = 0
	_next_heartbeat = now
	_ping_sent_at = -1
	_last_rx = now
	_set_state("ready", "")
	_log_ws("connect", "chat.ready", "success", int((Time.get_ticks_usec() - _connect_started) / 1000), 0)

func _valid_chat_ready(payload: Dictionary) -> bool:
	var version: Variant = payload.get("schema_version")
	if typeof(version) not in [TYPE_INT, TYPE_FLOAT] or version != 1:
		return false
	if payload.get("character_id") != _session.get("character_id", Character.DEFAULT_ID):
		return false
	var interaction: Variant = payload.get("interaction_id")
	return interaction is String and not interaction.strip_edges().is_empty()


func _handle_auth_error(event: Dictionary, now: int) -> void:
	var code := _error_code(event.payload, "AUTH_REJECTED")
	var detail := _payload_detail(event.payload)
	if code in TEMPORARY_AUTH:
		_log_auth(code, detail)
		_disconnect(now, code, detail)
	elif code in CONFIG_AUTH:
		_config_auth_error(code, detail)
	else:
		_reject_auth(code, detail)


func _config_auth_error(code: String, detail: String) -> void:
	_log_auth(code, detail)
	_close_socket()
	_session.clear()
	_fingerprint = ""
	_set_state("auth_config_error", code)
	_outbox.stop(code)
	system_error.emit(code)
func _send_control(type: String, payload: Dictionary, now: int) -> void:
	var packet := {"type":type, "payload":payload, "client_msg_id":"c-" + Crypto.new().generate_random_bytes(16).hex_encode(),
		"ts":int(Time.get_unix_time_from_system() * 1000), "reply_to":null}
	var encoded := JSON.stringify(packet)
	var error := ERR_UNAVAILABLE if _peer == null else _peer.send_text(encoded)
	if error != OK:
		_disconnect(now, "SEND_FAILED", Events.request_error_detail(error))
	else:
		_log_ws("send", type, "success", 0, encoded.length())

func _disconnect(now: int, code: String, detail: String = "") -> void:
	_log_ws("disconnect", code, "failure", int((Time.get_ticks_usec() - _connect_started) / 1000), 0, code, detail)
	_close_socket()
	_outbox.disconnected(now)
	_next_connect = now + mini(2000 * (1 << mini(_reconnect_attempt, 4)), 30000)
	_reconnect_attempt += 1
	_set_state("reconnecting", code)

func _close_socket() -> void:
	_connection_generation += 1
	_interaction_id = ""
	if _peer != null:
		_peer.close()
		_peer = null

func _protocol_error(now: int) -> void:
	system_error.emit("INVALID_RESPONSE")
	_disconnect(now, "INVALID_RESPONSE", "malformed WebSocket packet")

func _set_state(phase: String, code: String) -> void:
	_state = {"phase":phase, "code":code}
	state_changed.emit(get_state())
	_logger.record_as("system", "state_snapshot", {"level":"DEBUG",
		"data":{"phase":phase, "code":code, "reconnect":_reconnect_attempt}})

func _reject_auth(code: String, detail: String = "") -> void:
	_logger.record_as("network", "network_ws_auth", {"action":"auth", "outcome":"denied",
		"reason_code":code, "code":code,
		"subject":Schema.hash_subject(str(_session.get("server", "")), str(_session.get("username", ""))),
		"channel":"ws", "route":"/chat_ws", "duration_ms":0,
		"trace_id":_connect_trace if Schema.is_trace_id(_connect_trace) else Schema.new_trace_id("ws"),
		"detail":detail})
	_rejected = _fingerprint
	_rejected_code = code
	_close_socket()
	_session.clear()
	_fingerprint = ""
	_set_state("auth_rejected", code)
	_outbox.stop(code)
	system_error.emit(code)

static func _error_code(payload: Dictionary, fallback: String) -> String:
	return payload.code if payload.get("code") is String and not payload.code.is_empty() else fallback

func _log_auth(code: String, detail: String = "") -> void:
	_logger.record_as("network", "network_ws_auth", {"action":"auth", "outcome":"denied",
		"reason_code":code, "code":code,
		"subject":Schema.hash_subject(str(_session.get("server", "")), str(_session.get("username", ""))),
		"channel":"ws", "route":"/chat_ws", "duration_ms":0,
		"trace_id":_connect_trace if Schema.is_trace_id(_connect_trace) else Schema.new_trace_id("ws"),
		"detail":detail})

func _exit_tree() -> void:
	stop()

func _poll_socket(now: int) -> void:
	var peer: WebSocketPeer = _peer
	var generation: int = _connection_generation
	_peer.poll()
	var ready := _peer.get_ready_state()
	if ready == WebSocketPeer.STATE_OPEN:
		if _state.phase == "connecting":
			_deadline = now + Defaults.effective_timeout_ms(5000)
			_set_state("authenticating", "")
			_send_control("user_auth", {"username":_session.username, "token":_session.message_token,
				"capabilities":["negative_ack_v1"]}, now)
	# 关闭帧可能与 auth_error 或最终回复同批到达：先消费队列再决定是否重连。
	_receive_packets(now, generation)
	if _peer == peer and ready == WebSocketPeer.STATE_CLOSED:
		var close_code := _peer.get_close_code()
		var close_reason := _peer.get_close_reason()
		var detail := _close_detail(close_code, close_reason)
		if _state.phase == "authenticating" and close_code == 1008:
			_reject_auth("AUTH_REJECTED", detail)
		else:
			_disconnect(now, "SYSTEM_RUNTIME_NOT_READY" if close_code == 1013 else "CONNECTION_LOST", detail)

func _receive_packets(now: int, generation: int) -> void:
	var processed := 0
	while generation == _connection_generation and _can_receive(processed):
		var bytes := _peer.get_packet()
		var event := _parse_packet(bytes)
		if event.is_empty():
			_protocol_error(now)
			break
		_note_received(event, bytes.size(), now)
		_handle_event(event, now, generation)
		processed += 1

func _can_receive(processed: int) -> bool:
	return _peer != null and _peer.get_available_packet_count() > 0 and processed < 64

func _parse_packet(bytes: PackedByteArray) -> Dictionary:
	if not _peer.was_string_packet() or bytes.size() > MAX_PACKET:
		return {}
	var parser := JSON.new()
	if parser.parse(bytes.get_string_from_utf8()) != OK:
		return {}
	return parser.data if _valid_event(parser.data) else {}

func _note_received(event: Dictionary, bytes: int, now: int) -> void:
	_last_rx = now
	# 任何合法入站包都证明连接仍然活跃，长任务期间不能只等 hb_pong。
	_ping_sent_at = -1
	if _is_audio_event(event):
		if _audio_started < 0:
			_audio_started = now
		_audio_frames += 1
		_audio_bytes += event.payload.audio.length()
	else:
		_log_ws("receive", str(event.type), "success", 0, bytes)

func _is_audio_event(event: Dictionary) -> bool:
	var payload: Variant = event.get("payload", {})
	return event.get("type") == "agent_message" and payload is Dictionary \
		and payload.get("audio") is String and not payload.audio.is_empty()

func _valid_event(event: Variant) -> bool:
	return event is Dictionary and event.get("type") is String and event.get("payload") is Dictionary

func _dispatch_event(event: Dictionary, now: int) -> void:
	if event.type == "server_ack":
		if event.get("reply_to") is String:
			_outbox.acknowledge(event.reply_to, event.payload, now)
	elif event.type == "error":
		system_error.emit(_error_code(event.payload, "SERVER_ERROR"))
	else:
		event_received.emit(event.duplicate(true))

func _send_pending(now: int) -> void:
	var generation: int = _connection_generation
	var packets: Array[Dictionary] = _outbox.take_ready(now, _state.phase == "ready")
	for packet in packets:
		if generation != _connection_generation or _state.phase != "ready":
			return
		var encoded := JSON.stringify(packet)
		var error := ERR_UNAVAILABLE if _peer == null else _peer.send_text(encoded)
		if error != OK:
			_disconnect(now, "SEND_FAILED", Events.request_error_detail(error))
			break
		_log_ws("send", str(packet.get("type", "unknown")), "success", 0, encoded.length())

func _log_ws(action: String, method: String, outcome: String, duration_ms: int, bytes: int, code: String = "",
		detail: String = "") -> void:
	Events.ws(_logger, _connect_trace, action, method, outcome, duration_ms, bytes, code, detail)

func _close_detail(code: int, reason: String) -> String:
	var parts: Array[String] = []
	if code > 0:
		parts.append("close code %d" % code)
	if not reason.is_empty():
		parts.append("reason: " + Schema.sanitize_text(reason, 256))
	return "; ".join(parts)

func _payload_detail(payload: Dictionary) -> String:
	for key in ["detail", "message", "reason"]:
		var value: Variant = payload.get(key)
		if value is String and not value.is_empty():
			return Schema.sanitize_text(value, 512)
	return ""

func _flush_audio_access() -> void:
	if _audio_frames <= 0:
		return
	var now: int = _clock.call()
	Events.ws_audio(_logger, _connect_trace, _audio_frames, _audio_bytes, now - _audio_started)
	_audio_frames = 0
	_audio_bytes = 0
	_audio_started = -1
