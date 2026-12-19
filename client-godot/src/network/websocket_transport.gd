extends Node
## 聊天长连接状态机：连接、认证、chat.ready、心跳、重连退避与可靠发送队列。
## `phase` 对外仍是字符串；内部用 Phase 枚举约束状态迁移。

const Character = preload("res://src/domain/character.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const LogSchema = preload("res://src/logging/log_schema.gd")
const LogEvents = preload("res://src/logging/log_events.gd")
const Defaults = preload("res://src/network/network_defaults.gd")
const Outbox = preload("res://src/network/reliable_outbox.gd")

signal state_changed(state: Dictionary)
signal delivery_changed(id: String, state: String, code: String)
signal receipt_received(id: String, receipt: Dictionary)
signal event_received(event: Dictionary)
signal system_error_reported(code: String)
signal model_error_reported(message: String)

enum Phase {
	IDLE,
	CONNECTING,
	AUTHENTICATING,
	INITIALIZING,
	READY,
	RECONNECTING,
	AUTH_REJECTED,
	AUTH_CONFIG_ERROR,
}

const PLAYBACK_CAPABILITY := "chat_playback_v1"
const MAX_PACKET := Defaults.MAX_PACKET_BYTES
const MAX_QUEUED_PACKETS := 64
const MAX_PACKETS_PER_TICK := 64
const CHAT_READY_SCHEMA_VERSION := 1
const WS_CLOSE_POLICY_VIOLATION := 1008
const WS_CLOSE_TRY_AGAIN_LATER := 1013
const TEMPORARY_AUTH: Array[String] = [
	"AUTH_ATTEMPTS_EXCEEDED", "AUTH_TIMEOUT", "AUTH_UNAVAILABLE",
	"SYSTEM_RUNTIME_NOT_READY",
]
const CONFIG_AUTH: Array[String] = ["MISSING_AUTH_FIELDS"]

var _clock: Callable
var _outbox: Outbox = Outbox.new()
var _peer: WebSocketPeer
var _session: Dictionary = {}
var _state: Dictionary = {"phase": "idle", "code": ""}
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
var _connection_generation := 0
var _playback_enabled := false
var _interaction_id := ""


func _init(clock: Callable, logger: RefCounted) -> void:
	_clock = clock if clock.is_valid() else Time.get_ticks_msec
	_logger = logger
	_outbox.delivery_changed.connect(
		func(id: String, state: String, code: String) -> void:
			delivery_changed.emit(id, state, code)
	)
	_outbox.receipt_received.connect(
		func(id: String, receipt: Dictionary) -> void:
			receipt_received.emit(id, receipt)
	)


static func phase_text(phase: int) -> String:
	match phase:
		Phase.CONNECTING:
			return "connecting"
		Phase.AUTHENTICATING:
			return "authenticating"
		Phase.INITIALIZING:
			return "initializing"
		Phase.READY:
			return "ready"
		Phase.RECONNECTING:
			return "reconnecting"
		Phase.AUTH_REJECTED:
			return "auth_rejected"
		Phase.AUTH_CONFIG_ERROR:
			return "auth_config_error"
		_:
			return "idle"


func _phase() -> int:
	match str(_state.get("phase", "idle")):
		"connecting":
			return Phase.CONNECTING
		"authenticating":
			return Phase.AUTHENTICATING
		"initializing":
			return Phase.INITIALIZING
		"ready":
			return Phase.READY
		"reconnecting":
			return Phase.RECONNECTING
		"auth_rejected":
			return Phase.AUTH_REJECTED
		"auth_config_error":
			return Phase.AUTH_CONFIG_ERROR
		_:
			return Phase.IDLE


func start(session: Dictionary) -> Error:
	var server := str(session.get("server", ""))
	var username := str(session.get("username", ""))
	var token := str(session.get("message_token", ""))
	if server.is_empty() or username.is_empty() or token.is_empty():
		return ERR_INVALID_PARAMETER
	var base := ServerAddress.normalize(server)
	if base.is_empty() or not is_inside_tree():
		return ERR_INVALID_PARAMETER
	if not ServerAddress.allows_insecure(base):
		_logger.record_as("network", "network_ws_auth", {
			"action": "connect",
			"outcome": "denied",
			"reason_code": "INSECURE_SERVER",
			"code": "INSECURE_SERVER",
			"subject": LogSchema.hash_subject(base, username),
			"channel": "ws",
			"route": "/chat_ws",
			"duration_ms": 0,
		})
		return ERR_INVALID_PARAMETER
	var fingerprint := JSON.stringify([base, username, token]).sha256_text()
	stop()
	if fingerprint == _rejected:
		_logger.record_as("network", "network_ws_auth", {
			"action": "auth",
			"outcome": "denied",
			"reason_code": _rejected_code,
			"code": _rejected_code,
			"subject": LogSchema.hash_subject(base, username),
			"channel": "ws",
			"route": "/chat_ws",
			"duration_ms": 0,
			"trace_id": LogSchema.new_trace_id("ws"),
		})
		_set_state(Phase.AUTH_REJECTED, _rejected_code)
		return ERR_UNAUTHORIZED
	_rejected = ""
	_rejected_code = ""
	_session = {
		"server": base,
		"username": username,
		"message_token": token,
		"character_id": str(
			session.get("character_id", Character.DEFAULT_ID)
		),
	}
	_fingerprint = fingerprint
	_reconnect_attempt = 0
	_connect_started = Time.get_ticks_usec()
	_connect_trace = LogSchema.new_trace_id("ws")
	_connect_socket(_clock.call())
	return OK


func send_event(
	type: String,
	payload: Dictionary,
	durable: bool = false,
	parallel: bool = false,
	client_msg_id: String = ""
) -> String:
	if _phase() in [Phase.IDLE, Phase.AUTH_REJECTED, Phase.AUTH_CONFIG_ERROR]:
		return ""
	if not durable and _phase() != Phase.READY:
		return ""
	return _outbox.enqueue(
		type, payload, durable, _clock.call(), parallel, client_msg_id
	)


## 不进可靠发送队列、不等 server_ack 的直接发送。
## 连接未就绪时直接丢弃并返回 false：不排队，也不会在重连后补发。
func send_direct(type: String, payload: Dictionary) -> bool:
	if _phase() != Phase.READY or _peer == null:
		LogEvents.record_websocket_event(
			_logger,
			_connect_trace,
			"send",
			type,
			"cancelled",
			0,
			0,
			"DISCONNECTED",
			"connection not ready (%s); %s dropped without queueing"
			% [str(_state.get("phase", "")), type],
			"DEBUG",
		)
		return false
	var encoded := JSON.stringify({
		"type": type,
		"payload": payload,
		"ts": int(Time.get_unix_time_from_system() * 1000),
	})
	if encoded.to_utf8_buffer().size() > MAX_PACKET:
		_log_ws(
			"send", type, "failure", 0, encoded.length(), "SEND_REJECTED",
			"packet exceeds the %d MiB limit" % (MAX_PACKET / (1024 * 1024)),
		)
		return false
	var error := _peer.send_text(encoded)
	if error != OK:
		_disconnect(
			_clock.call(), "SEND_FAILED",
			LogEvents.describe_request_error(error),
		)
		return false
	_log_ws("send", type, "success", 0, encoded.length())
	return true


## 回执只对当前连接生效，不进入可靠发件箱，也不占用用户消息的确认槽。
func report_playback(id: String, outcome: String) -> void:
	if _playback_enabled:
		send_direct("playback." + outcome, {"message_id": id})


func get_state() -> Dictionary:
	return _state.duplicate()


func stop() -> void:
	_flush_audio_access()
	_close_socket()
	_session.clear()
	_fingerprint = ""
	_set_state(Phase.IDLE, "")
	_outbox.stop()


func cancel_connection() -> void:
	_flush_audio_access()
	_close_socket()
	_set_state(Phase.IDLE, "CANCELLED")
	_outbox.stop("CANCELLED")


func retry_connection() -> void:
	if _session.is_empty():
		return
	var now: int = _clock.call()
	_close_socket()
	_outbox.notify_disconnected(now)
	_reconnect_attempt = 0
	_connect_started = Time.get_ticks_usec()
	_connect_trace = LogSchema.new_trace_id("ws")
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
	if _phase() == Phase.RECONNECTING and now >= _next_connect:
		_connect_socket(now)


func _tick_deadline(now: int) -> void:
	var phase := _phase()
	if (
		phase not in [Phase.CONNECTING, Phase.AUTHENTICATING, Phase.INITIALIZING]
		or now < _deadline
	):
		return
	var code := "CONNECT_TIMEOUT"
	var detail := "WebSocket connect deadline exceeded"
	if phase == Phase.AUTHENTICATING:
		code = "AUTH_TIMEOUT"
		detail = "WebSocket auth deadline exceeded"
	elif phase == Phase.INITIALIZING:
		code = "CHAT_READY_TIMEOUT"
		detail = "chat.ready deadline exceeded"
	_disconnect(now, code, detail)


func _tick_heartbeat(now: int) -> void:
	if _phase() != Phase.READY:
		return
	# TCP 半开时 WebSocketPeer 仍会报 OPEN；只发不收会让连接永远停在 ready。
	if (
		_ping_sent_at >= 0
		and now - _ping_sent_at
		>= Defaults.effective_timeout_ms(Defaults.HEARTBEAT_RESPONSE_TIMEOUT_MS)
	):
		_disconnect(now, "HEARTBEAT_TIMEOUT", "heartbeat response deadline exceeded")
		return
	if (
		now - _last_rx
		>= Defaults.effective_timeout_ms(Defaults.SOCKET_IDLE_TIMEOUT_MS)
	):
		_disconnect(now, "HEARTBEAT_TIMEOUT", "socket traffic deadline exceeded")
		return
	if now >= _next_heartbeat:
		_ping_id += 1
		_next_heartbeat = now + Defaults.HEARTBEAT_PING_INTERVAL_MS
		_ping_sent_at = now
		_send_control("hb_ping", {"ping_id": _ping_id}, now)


func _tick_audio_flush(now: int) -> void:
	if (
		_audio_started >= 0
		and now - _audio_started >= Defaults.AUDIO_SUMMARY_INTERVAL_MS
	):
		_flush_audio_access()


func _connect_socket(now: int) -> void:
	_close_socket()
	_peer = WebSocketPeer.new()
	_peer.inbound_buffer_size = MAX_PACKET
	_peer.outbound_buffer_size = MAX_PACKET
	_peer.max_queued_packets = MAX_QUEUED_PACKETS
	var base := str(_session.get("server", ""))
	var url := (
		("wss://" + base.substr(8) if base.begins_with("https://")
		else "ws://" + base.substr(7))
		+ "/chat_ws"
	)
	_deadline = now + Defaults.effective_timeout_ms(Defaults.CONNECT_TIMEOUT_MS)
	_ping_id = 0
	_ping_sent_at = -1
	_last_rx = now
	_set_state(Phase.CONNECTING, "")
	if _peer.connect_to_url(url) != OK:
		_disconnect(now, "CONNECTION_FAILED", "WebSocketPeer.connect_to_url failed")


func _handle_event(
	event: Dictionary, now: int, generation: int = -1
) -> void:
	if generation >= 0 and generation != _connection_generation:
		return
	if _phase() in [
		Phase.IDLE, Phase.RECONNECTING, Phase.AUTH_REJECTED,
		Phase.AUTH_CONFIG_ERROR,
	]:
		return
	var event_type := str(event.get("type", ""))
	var payload: Dictionary = event.get("payload", {})
	if event_type == "chat.ready":
		_handle_chat_ready(payload, now)
		return
	if event_type == "auth_ok":
		_handle_auth_ok(payload, now)
		return
	_handle_control_event(event, now)


func _handle_control_event(event: Dictionary, now: int) -> void:
	var event_type := str(event.get("type", ""))
	var payload: Dictionary = event.get("payload", {})
	if event_type == "auth_error":
		if _phase() == Phase.AUTHENTICATING:
			_handle_auth_error(payload, now)
		return
	# 限流、系统未就绪等错误不是凭据失败，不能写永久黑名单。
	if (
		event_type == "error"
		and _phase() in [Phase.AUTHENTICATING, Phase.INITIALIZING]
	):
		_disconnect(
			now,
			_error_code(payload, "AUTH_UNAVAILABLE"),
			_payload_detail(payload),
		)
		return
	if event_type == "hb_pong":
		_ping_sent_at = -1
		_last_rx = now
		return
	if event_type == "system_ready":
		return
	if event_type == "system_not_ready":
		_disconnect(
			now, "SYSTEM_RUNTIME_NOT_READY", _payload_detail(payload)
		)
		return
	if _phase() != Phase.READY:
		return
	_dispatch_event(event, now)


func _handle_auth_ok(payload: Dictionary, now: int) -> void:
	if _phase() != Phase.AUTHENTICATING:
		return
	var capabilities: Variant = payload.get("capabilities")
	_playback_enabled = capabilities is Array and PLAYBACK_CAPABILITY in capabilities
	_last_rx = now
	_deadline = (
		now + Defaults.effective_timeout_ms(Defaults.AUTH_READY_TIMEOUT_MS)
	)
	_set_state(Phase.INITIALIZING, "")
	_log_ws(
		"connect", "auth_ok", "success",
		int((Time.get_ticks_usec() - _connect_started) / 1000.0), 0,
	)


func _handle_chat_ready(payload: Dictionary, now: int) -> void:
	if _phase() != Phase.INITIALIZING or not _valid_chat_ready(payload):
		return
	_interaction_id = str(payload.get("interaction_id", ""))
	_reconnect_attempt = 0
	_next_heartbeat = now
	_ping_sent_at = -1
	_last_rx = now
	_set_state(Phase.READY, "")
	_log_ws(
		"connect", "chat.ready", "success",
		int((Time.get_ticks_usec() - _connect_started) / 1000.0), 0,
	)


func _valid_chat_ready(payload: Dictionary) -> bool:
	var version: Variant = payload.get("schema_version")
	if (
		typeof(version) not in [TYPE_INT, TYPE_FLOAT]
		or int(version) != CHAT_READY_SCHEMA_VERSION
	):
		return false
	if (
		str(payload.get("character_id", ""))
		!= str(_session.get("character_id", Character.DEFAULT_ID))
	):
		return false
	var interaction: Variant = payload.get("interaction_id")
	return (
		interaction is String
		and not str(interaction).strip_edges().is_empty()
	)


func _handle_auth_error(payload: Dictionary, now: int) -> void:
	var code := _error_code(payload, "AUTH_REJECTED")
	var detail := _payload_detail(payload)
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
	_set_state(Phase.AUTH_CONFIG_ERROR, code)
	_outbox.stop(code)
	system_error_reported.emit(code)


func _send_control(type: String, payload: Dictionary, now: int) -> void:
	var packet := {
		"type": type,
		"payload": payload,
		"client_msg_id": (
			"c-" + Crypto.new().generate_random_bytes(
				Defaults.CLIENT_MSG_ID_BYTES
			).hex_encode()
		),
		"ts": int(Time.get_unix_time_from_system() * 1000),
		"reply_to": null,
	}
	var encoded := JSON.stringify(packet)
	var error := ERR_UNAVAILABLE if _peer == null else _peer.send_text(encoded)
	if error != OK:
		_disconnect(
			now, "SEND_FAILED", LogEvents.describe_request_error(error)
		)
	else:
		_log_ws("send", type, "success", 0, encoded.length())


func _disconnect(now: int, code: String, detail: String = "") -> void:
	_log_ws(
		"disconnect", code, "failure",
		int((Time.get_ticks_usec() - _connect_started) / 1000.0), 0,
		code, detail,
	)
	_close_socket()
	_outbox.notify_disconnected(now)
	_next_connect = (
		now + mini(
			Defaults.RECONNECT_BASE_DELAY_MS * (1 << mini(_reconnect_attempt, 4)),
			Defaults.RECONNECT_MAX_DELAY_MS,
		)
	)
	_reconnect_attempt += 1
	_set_state(Phase.RECONNECTING, code)


func _close_socket() -> void:
	_playback_enabled = false
	_connection_generation += 1
	_interaction_id = ""
	if _peer != null:
		_peer.close()
		_peer = null


func _protocol_error(now: int) -> void:
	system_error_reported.emit("INVALID_RESPONSE")
	_disconnect(now, "INVALID_RESPONSE", "malformed WebSocket packet")


func _set_state(phase: int, code: String) -> void:
	var text := phase_text(phase)
	_state = {"phase": text, "code": code}
	state_changed.emit(get_state())
	_logger.record_as("system", "state_snapshot", {
		"level": "DEBUG",
		"data": {
			"phase": text,
			"code": code,
			"reconnect": _reconnect_attempt,
		},
	})


func _reject_auth(code: String, detail: String = "") -> void:
	_logger.record_as("network", "network_ws_auth", {
		"action": "auth",
		"outcome": "denied",
		"reason_code": code,
		"code": code,
		"subject": LogSchema.hash_subject(
			str(_session.get("server", "")),
			str(_session.get("username", "")),
		),
		"channel": "ws",
		"route": "/chat_ws",
		"duration_ms": 0,
		"trace_id": (
			_connect_trace
			if LogSchema.is_trace_id(_connect_trace)
			else LogSchema.new_trace_id("ws")
		),
		"detail": detail,
	})
	_rejected = _fingerprint
	_rejected_code = code
	_close_socket()
	_session.clear()
	_fingerprint = ""
	_set_state(Phase.AUTH_REJECTED, code)
	_outbox.stop(code)
	system_error_reported.emit(code)


static func _error_code(payload: Dictionary, fallback: String) -> String:
	var code: Variant = payload.get("code")
	return (
		str(code)
		if code is String and not str(code).is_empty()
		else fallback
	)


func _log_auth(code: String, detail: String = "") -> void:
	_logger.record_as("network", "network_ws_auth", {
		"action": "auth",
		"outcome": "denied",
		"reason_code": code,
		"code": code,
		"subject": LogSchema.hash_subject(
			str(_session.get("server", "")),
			str(_session.get("username", "")),
		),
		"channel": "ws",
		"route": "/chat_ws",
		"duration_ms": 0,
		"trace_id": (
			_connect_trace
			if LogSchema.is_trace_id(_connect_trace)
			else LogSchema.new_trace_id("ws")
		),
		"detail": detail,
	})


func _exit_tree() -> void:
	stop()


func _poll_socket(now: int) -> void:
	var peer: WebSocketPeer = _peer
	var generation: int = _connection_generation
	_peer.poll()
	var peer_state := _peer.get_ready_state()
	if peer_state == WebSocketPeer.STATE_OPEN:
		if _phase() == Phase.CONNECTING:
			_deadline = (
				now + Defaults.effective_timeout_ms(
					Defaults.AUTH_SEND_TIMEOUT_MS
				)
			)
			_set_state(Phase.AUTHENTICATING, "")
			_send_control("user_auth", {
				"username": str(_session.get("username", "")),
				"token": str(_session.get("message_token", "")),
				"capabilities": ["negative_ack_v1", PLAYBACK_CAPABILITY],
			}, now)
	# 关闭帧可能与 auth_error 或最终回复同批到达：先消费队列再决定是否重连。
	_receive_packets(now, generation)
	if _peer == peer and peer_state == WebSocketPeer.STATE_CLOSED:
		var close_code := _peer.get_close_code()
		var close_reason := _peer.get_close_reason()
		var detail := _close_detail(close_code, close_reason)
		if (
			_phase() == Phase.AUTHENTICATING
			and close_code == WS_CLOSE_POLICY_VIOLATION
		):
			_reject_auth("AUTH_REJECTED", detail)
		else:
			_disconnect(
				now,
				"SYSTEM_RUNTIME_NOT_READY"
				if close_code == WS_CLOSE_TRY_AGAIN_LATER
				else "CONNECTION_LOST",
				detail,
			)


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
	return (
		_peer != null
		and _peer.get_available_packet_count() > 0
		and processed < MAX_PACKETS_PER_TICK
	)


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
		var payload: Dictionary = event.get("payload", {})
		_audio_bytes += str(payload.get("audio", "")).length()
	else:
		_log_ws("receive", str(event.get("type", "")), "success", 0, bytes)


func _is_audio_event(event: Dictionary) -> bool:
	var payload: Variant = event.get("payload", {})
	return (
		str(event.get("type", "")) == "agent_message"
		and payload is Dictionary
		and payload.get("audio") is String
		and not str(payload.get("audio", "")).is_empty()
	)


func _valid_event(event: Variant) -> bool:
	return (
		event is Dictionary
		and event.get("type") is String
		and event.get("payload") is Dictionary
	)


func _dispatch_event(event: Dictionary, now: int) -> void:
	var event_type := str(event.get("type", ""))
	var payload: Dictionary = event.get("payload", {})
	if event_type == "server_ack":
		var reply_to: Variant = event.get("reply_to")
		if reply_to is String:
			_outbox.acknowledge(str(reply_to), payload, now)
	elif event_type == "error":
		_dispatch_error(payload)
	else:
		event_received.emit(event.duplicate(true))


func _dispatch_error(payload: Dictionary) -> void:
	var code := _error_code(payload, "SERVER_ERROR")
	if code != "LLM_CLIENT_ERROR":
		system_error_reported.emit(code)
		return
	# 仅采用服务端给用户的提示，detail 可能含供应商原始响应。
	var message: Variant = payload.get("message")
	model_error_reported.emit(LogSchema.sanitize_text(message, 512) if message is String else "")


func _send_pending(now: int) -> void:
	var generation: int = _connection_generation
	var packets: Array[Dictionary] = _outbox.take_ready(
		now, _phase() == Phase.READY
	)
	for packet in packets:
		if generation != _connection_generation or _phase() != Phase.READY:
			return
		var encoded := JSON.stringify(packet)
		var error := ERR_UNAVAILABLE if _peer == null else _peer.send_text(encoded)
		if error != OK:
			_disconnect(
				now, "SEND_FAILED", LogEvents.describe_request_error(error)
			)
			break
		_log_ws(
			"send", str(packet.get("type", "unknown")), "success", 0,
			encoded.length(),
		)


func _log_ws(
	action: String,
	method: String,
	outcome: String,
	duration_ms: int,
	bytes: int,
	code: String = "",
	detail: String = ""
) -> void:
	LogEvents.record_websocket_event(
		_logger, _connect_trace, action, method, outcome, duration_ms, bytes,
		code, detail,
	)


func _close_detail(code: int, reason: String) -> String:
	var parts: Array[String] = []
	if code > 0:
		parts.append("close code %d" % code)
	if not reason.is_empty():
		parts.append("reason: " + LogSchema.sanitize_text(reason, 256))
	return "; ".join(parts)


func _payload_detail(payload: Dictionary) -> String:
	for key in ["detail", "message", "reason"]:
		var value: Variant = payload.get(key)
		if value is String and not value.is_empty():
			return LogSchema.sanitize_text(value, 512)
	return ""


func _flush_audio_access() -> void:
	if _audio_frames <= 0:
		return
	var now: int = _clock.call()
	LogEvents.record_ws_audio_summary(
		_logger, _connect_trace, _audio_frames, _audio_bytes,
		now - _audio_started,
	)
	_audio_frames = 0
	_audio_bytes = 0
	_audio_started = -1
