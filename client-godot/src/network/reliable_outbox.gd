extends RefCounted
## WebSocket 可靠发送队列：durable 包串行发送，ACK/NACK 驱动退避重试；
## 超龄包进入 uncertain，断线时非 durable 包直接失败，避免无限滞留。

const Defaults = preload("res://src/network/network_defaults.gd")

signal delivery_changed(id: String, state: String, code: String)
signal receipt_received(id: String, receipt: Dictionary)

const MAX_AGE_MS := 240000
const RETRY_DELAYS_MS: Array[int] = [
	1000, 2000, 4000, 8000, 16000, 30000, 30000, 30000,
]
const MAX_PENDING := 128
const ACK_TIMEOUT_MS := 10000
const ACK_TIMEOUT_STREAM_MS := 5000
const MAX_PACKET_BYTES := Defaults.MAX_PACKET_BYTES
const CLIENT_MSG_ID_BYTES := Defaults.CLIENT_MSG_ID_BYTES
const STREAMING_TYPES: Array[String] = [
	"user_image_selecting", "user_image_selecting_cancel",
]

var _pending: Dictionary = {}


func enqueue(
	type: String,
	payload: Dictionary,
	durable: bool,
	now_ms: int,
	parallel: bool = false,
	client_msg_id: String = ""
) -> String:
	if _pending.size() >= MAX_PENDING:
		return ""
	var id := (
		client_msg_id
		if not client_msg_id.is_empty()
		else "c-" + Crypto.new().generate_random_bytes(CLIENT_MSG_ID_BYTES).hex_encode()
	)
	if _pending.has(id):
		var existing: Dictionary = _pending[id]
		var existing_packet: Dictionary = existing.get("packet", {})
		var same_type := str(existing_packet.get("type", "")) == type
		var same_payload := (
			JSON.stringify(existing_packet.get("payload", {}))
			== JSON.stringify(payload)
		)
		return id if same_type and same_payload else ""
	var packet := {
		"type": type,
		"payload": payload.duplicate(true),
		"client_msg_id": id,
		"ts": int(Time.get_unix_time_from_system() * 1000),
		"reply_to": null,
	}
	if JSON.stringify(packet).to_utf8_buffer().size() > MAX_PACKET_BYTES:
		return ""
	_pending[id] = {
		"packet": packet,
		"durable": durable,
		"parallel": parallel,
		"created": now_ms,
		"ready": now_ms,
		"deadline": 0,
		"attempts": 0,
		"waiting": false,
	}
	delivery_changed.emit(id, "queued", "")
	return id


func take_ready(now_ms: int, connected: bool) -> Array[Dictionary]:
	# 过期判断不看连接状态，断线时排队项也不能永久滞留。
	_expire_pending(now_ms, connected)
	var packets: Array[Dictionary] = []
	if not connected:
		return packets
	var durable_blocked := false
	for id in _pending.keys():
		var entry: Dictionary = _pending[id]
		var is_durable := bool(entry.get("durable", false))
		if is_durable and not bool(entry.get("parallel", false)):
			if durable_blocked:
				continue
			durable_blocked = true
		if bool(entry.get("waiting", false)) or now_ms < int(entry.get("ready", 0)):
			continue
		entry["waiting"] = true
		entry["attempts"] = int(entry.get("attempts", 0)) + 1
		var packet: Dictionary = entry.get("packet", {})
		var timeout := (
			ACK_TIMEOUT_STREAM_MS
			if str(packet.get("type", "")) in STREAMING_TYPES
			else ACK_TIMEOUT_MS
		)
		entry["deadline"] = now_ms + timeout
		packets.append(packet.duplicate(true))
		delivery_changed.emit(id, "sending", "")
	return packets


func acknowledge(reply_to: String, payload: Dictionary, now_ms: int) -> void:
	if not _pending.has(reply_to):
		return
	var entry: Dictionary = _pending[reply_to]
	if int(entry.get("attempts", 0)) == 0:
		return
	if (
		bool(entry.get("durable", false))
		and now_ms - int(entry.get("created", 0)) >= MAX_AGE_MS
	):
		_finish(reply_to, "uncertain", "DELIVERY_UNCERTAIN")
		return
	# 旧服务端 ACK 不带 ok：只有 JSON 布尔 false 才算否定 ACK。
	var payload_ok: Variant = payload.get("ok")
	if typeof(payload_ok) != TYPE_BOOL or bool(payload_ok):
		var receipt: Dictionary = {}
		for key in [
			"message_uuid", "index", "history_epoch",
			"client_request_id", "duplicate",
		]:
			if payload.has(key):
				receipt[key] = payload[key]
		if not receipt.is_empty():
			receipt_received.emit(reply_to, receipt)
		_finish(reply_to, "sent", "OK")
		return
	_reject_delivery(reply_to, payload, now_ms)


func notify_disconnected(now_ms: int) -> void:
	for id in _pending.keys():
		var entry: Dictionary = _pending[id]
		if not bool(entry.get("durable", false)):
			_finish(id, "failed", "DISCONNECTED")
		elif bool(entry.get("waiting", false)):
			_retry_or_finish(id, now_ms, "DISCONNECTED")


func stop(code: String = "TRANSPORT_STOPPED") -> void:
	var ids := _pending.keys()
	_pending.clear()
	for id in ids:
		delivery_changed.emit(id, "failed", code)


func _retry_or_finish(id: String, now_ms: int, code: String) -> void:
	var entry: Dictionary = _pending[id]
	if not bool(entry.get("durable", false)):
		_finish(id, "failed", code)
		return
	var retry_index: int = int(entry.get("attempts", 0)) - 1
	if retry_index >= RETRY_DELAYS_MS.size():
		_finish(id, "uncertain", "DELIVERY_UNCERTAIN")
		return
	var ready: int = now_ms + RETRY_DELAYS_MS[retry_index]
	if ready - int(entry.get("created", 0)) >= MAX_AGE_MS:
		_finish(id, "uncertain", "DELIVERY_UNCERTAIN")
		return
	entry["waiting"] = false
	entry["ready"] = ready
	delivery_changed.emit(id, "queued", code)


func _finish(id: String, state: String, code: String) -> void:
	_pending.erase(id)
	delivery_changed.emit(id, state, code)


func _expire_pending(now_ms: int, connected: bool) -> void:
	for id in _pending.keys():
		var entry: Dictionary = _pending[id]
		var created := int(entry.get("created", 0))
		if bool(entry.get("durable", false)) and now_ms - created >= MAX_AGE_MS:
			_finish(id, "uncertain", "DELIVERY_UNCERTAIN")
		elif not connected and not bool(entry.get("durable", false)):
			_finish(id, "failed", "DISCONNECTED")
		elif (
			bool(entry.get("waiting", false))
			and now_ms >= int(entry.get("deadline", 0))
		):
			_retry_or_finish(id, now_ms, "ACK_TIMEOUT")


func _reject_delivery(reply_to: String, payload: Dictionary, now_ms: int) -> void:
	var code := str(payload.get("code", "REJECTED"))
	if code.is_empty():
		code = "REJECTED"
	var retryable: Variant = payload.get("retryable")
	if typeof(retryable) == TYPE_BOOL and bool(retryable):
		# 退避期间重复的 NACK 不能重复扣减重试次数。
		if bool(_pending.get(reply_to, {}).get("waiting", false)):
			_retry_or_finish(reply_to, now_ms, code)
	else:
		_finish(reply_to, "failed", code)
