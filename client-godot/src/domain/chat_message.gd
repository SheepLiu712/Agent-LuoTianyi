extends RefCounted
class_name ChatMessage
## origin 是消息来源的唯一依据，history 仅兼容旧快照。

const DeliveryState = preload("res://src/domain/delivery_state.gd")
const MessageIdentity = preload("res://src/domain/message_identity.gd")
const MessageTime = preload("res://src/domain/message_time.gd")
const MessageUUID = preload("res://src/domain/message_uuid.gd")
const JsonNumber = preload("res://src/domain/json_number.gd")

enum Role { USER, ASSISTANT, SYSTEM }
enum Kind { TEXT, IMAGE, AUDIO, SING, CMD, CALL, VOICE_CALL }
enum Origin { LOCAL, REALTIME, HISTORY }
const ORIGINS: Array[String] = ["local", "live", "history"]

var identity: MessageIdentity
var delivery: DeliveryState
var role: Role = Role.USER
var kind: Kind = Kind.TEXT
var origin: Origin = Origin.LOCAL
var text := ""
## UI 接受 Unix 秒或无时区日历串，timestamp_ms 沿用本地库的墙钟毫秒。
var timestamp: Variant = ""
var timestamp_ms := 0
var is_ephemeral := false
var stream_complete := true
var media: Array[Dictionary] = []
var image := ""
var payload: Dictionary = {}
var server_index := -1
var history_epoch := ""
var user_id := ""
var character_id := ""
var restored := false
var local_seq := -1
var attempts := 0


func _init(key: MessageIdentity = MessageIdentity.new(), state: DeliveryState = DeliveryState.new()) -> void:
	identity = key
	delivery = state


static func local(kind_value: Kind, body: String, waiting_history: bool = false) -> ChatMessage:
	var key := MessageIdentity.new(MessageUUID.create())
	var message := ChatMessage.new(key, DeliveryState.queued(waiting_history))
	message.kind = kind_value
	message.text = body
	message._set_time(Time.get_unix_time_from_system())
	return message


## reply 是逐句播放队列中已聚合的正文，timestamp 已由会话换成秒。
static func from_reply(uuid: String, reply: Dictionary, existing: Dictionary = {}) -> ChatMessage:
	var message: ChatMessage
	if existing.is_empty():
		var key := MessageIdentity.new(uuid, MessageIdentity.SERVER)
		message = ChatMessage.new(key, DeliveryState.new(DeliveryState.RECEIVED))
		message.origin = Origin.REALTIME
		message.role = Role.ASSISTANT
		message._set_time(reply.get("timestamp", 0.0))
	else:
		# 正式记录可能先于流式尾包到达，保留已确认的身份、序号和媒体。
		message = from_dict(existing)
	message.text = str(reply.get("text", ""))
	message.is_ephemeral = bool(reply.get("ephemeral", false))
	message.stream_complete = bool(reply.get("final", false))
	return message


## HTTP 历史项和 WebSocket message.committed 使用相同的正式行格式。
static func from_history(item: Dictionary, context: Dictionary = {}) -> ChatMessage:
	var key := MessageIdentity.new(str(item.get("uuid", "")), MessageIdentity.SERVER)
	var message := ChatMessage.new(key, DeliveryState.new(DeliveryState.RECEIVED))
	var request: Variant = item.get("client_request_id")
	if request is String:
		message.identity.client_request_id = request
	message.origin = Origin.HISTORY
	message.role = _parse_role(str(item.get("source", "user")))
	message.kind = _parse_kind(str(item.get("type", "text")))
	message.text = "" if message.kind == Kind.IMAGE else str(item.get("content", ""))
	message._set_time(item.get("timestamp", ""))
	message.server_index = JsonNumber.parse_index(item.get("index"))
	message.history_epoch = str(context.get("history_epoch", item.get("history_epoch", "")))
	message.user_id = str(context.get("user_id", item.get("user_id", "")))
	message.character_id = str(context.get("character_id", item.get("character_id", "")))
	message.media = _copy_media(item.get("media", []))
	return message


static func from_sqlite(row: Dictionary) -> ChatMessage:
	var is_local := row.get("local_seq") != null
	var key := MessageIdentity.from_dict(row, MessageIdentity.LOCAL if is_local else MessageIdentity.SERVER)
	var status := str(row.get("state", DeliveryState.RECEIVED)) if is_local else DeliveryState.RECEIVED
	var message := ChatMessage.new(key, DeliveryState.new(status, str(row.get("error_code", ""))))
	message.restored = true
	message.role = _parse_role(str(row.get("role", "user")))
	message.kind = _parse_kind(str(row.get("kind", "text")))
	message.text = str(row.get("content", ""))
	message.timestamp_ms = int(row.get("sent_ts_ms", 0))
	message.timestamp = MessageTime.format_display_text(message.timestamp_ms)
	message.server_index = int(row.get("server_index", -1))
	message.history_epoch = str(row.get("history_epoch", ""))
	if is_local:
		message.origin = Origin.REALTIME if message.role == Role.ASSISTANT else Origin.LOCAL
		message.stream_complete = bool(row.get("stream_complete", true))
		message.local_seq = int(row.get("local_seq", 0))
		message.attempts = int(row.get("attempts", 0))
		var raw := str(row.get("payload_json", ""))
		var entry: Variant = JSON.parse_string(raw) if not raw.is_empty() else {}
		message.payload = entry if entry is Dictionary else {}
	else:
		message.origin = Origin.HISTORY
		message.user_id = str(row.get("user_id", ""))
		message.character_id = str(row.get("character_id", ""))
		message.media = _copy_media(JSON.parse_string(str(row.get("media_json", "[]"))))
	return message


static func from_dict(data: Dictionary) -> ChatMessage:
	var parsed_role := _parse_role(str(data.get("role", "user")))
	var parsed_origin := _parse_origin(data)
	var local_user := parsed_origin == Origin.LOCAL and parsed_role == Role.USER
	var source := MessageIdentity.LOCAL if local_user else MessageIdentity.SERVER
	var status := DeliveryState.PENDING if local_user else DeliveryState.RECEIVED
	var state := DeliveryState.new(str(data.get("status", status)), str(data.get("code", "")))
	var message := ChatMessage.new(MessageIdentity.from_dict(data, source), state)
	message.role = parsed_role
	message.origin = parsed_origin
	message.kind = _parse_kind(str(data.get("type", "text")))
	message.text = str(data.get("text", ""))
	message._set_time(data.get("timestamp", ""), int(data.get("timestamp_ms", -1)))
	message.is_ephemeral = bool(data.get("is_ephemeral", false))
	message.stream_complete = bool(data.get("stream_complete", true))
	message.media = _copy_media(data.get("media", []))
	message.image = str(data.get("image", ""))
	var entry: Variant = data.get("payload", {})
	message.payload = entry.duplicate(true) if entry is Dictionary else {}
	message.server_index = int(data.get("server_index", data.get("index", -1)))
	message.history_epoch = str(data.get("history_epoch", ""))
	message.user_id = str(data.get("user_id", ""))
	message.character_id = str(data.get("character_id", ""))
	message.restored = bool(data.get("restored", false))
	message.local_seq = int(data.get("local_seq", -1))
	message.attempts = int(data.get("attempts", 0))
	return message


func is_from_history() -> bool:
	return origin == Origin.HISTORY


func can_advance_reading_position() -> bool:
	return not is_ephemeral and (is_from_history() or role == Role.ASSISTANT)


func can_retry() -> bool:
	return role == Role.USER and identity.is_local() and delivery.can_retry()


func duplicate_model() -> ChatMessage:
	return from_dict(to_dict())


## 同一 UUID 的历史页保留屏幕上的正文，committed 则带来正式正文。流式状态始终由实时回复控制。
func merge_into(existing: Dictionary, keep_text: bool = true) -> void:
	if not is_from_history():
		if existing.get("timestamp") == null:
			existing["timestamp"] = timestamp
			existing["timestamp_ms"] = timestamp_ms
		return
	var snapshot := to_dict()
	if keep_text:
		snapshot.erase("text")
	snapshot.erase("is_ephemeral")
	snapshot.erase("stream_complete")
	existing.merge(snapshot, true)


func to_local_patch() -> Dictionary:
	return {
		"state": delivery.status, "error_code": delivery.code, "content": text,
		"stream_complete": stream_complete, "server_uuid": identity.server_uuid,
		"server_index": server_index, "history_epoch": history_epoch,
	}


func to_dict() -> Dictionary:
	var data := identity.to_dict()
	delivery.write_to(data)
	data.merge({
		"role": Role.keys()[role].to_lower(), "type": Kind.keys()[kind].to_lower(),
		"origin": ORIGINS[origin], "history": is_from_history(), "content_origin": ORIGINS[origin],
		"text": text, "timestamp": timestamp, "timestamp_ms": timestamp_ms,
		"is_ephemeral": is_ephemeral, "stream_complete": stream_complete,
		"media": media.duplicate(true), "server_index": server_index, "history_epoch": history_epoch,
		"user_id": user_id, "character_id": character_id, "restored": restored,
	})
	# 翻页以 index 的存在判断正式行，收到 ACK 的本地尾部只有 server_index。
	if is_from_history():
		data["index"] = server_index
	if not image.is_empty():
		data["image"] = image
	if local_seq >= 0 or not payload.is_empty():
		data["payload"] = payload.duplicate(true)
	if local_seq >= 0:
		data["local_seq"] = local_seq
		data["attempts"] = attempts
	return data


func _set_time(value: Variant, ms: int = -1) -> void:
	timestamp = value if value is String or value is int or value is float else ""
	timestamp_ms = ms if ms >= 0 else MessageTime.convert_to_display_ms(timestamp)
	if timestamp is String and timestamp.is_empty() and timestamp_ms > 0:
		timestamp = MessageTime.format_display_text(timestamp_ms)


static func _parse_role(value: String) -> Role:
	if value == "agent":
		return Role.ASSISTANT
	return Role.get(value.to_upper(), Role.USER)


static func _parse_kind(value: String) -> Kind:
	return Kind.get(value.to_upper(), Kind.TEXT)


static func _parse_origin(data: Dictionary) -> Origin:
	var fallback := "history" if data.get("history", false) == true else "local"
	match data.get("origin", fallback):
		"history":
			return Origin.HISTORY
		"live", "realtime":
			return Origin.REALTIME
	return Origin.LOCAL


static func _copy_media(raw: Variant) -> Array[Dictionary]:
	var result: Array[Dictionary] = []
	if raw is Array:
		for item: Variant in raw:
			if not item is Dictionary:
				continue
			var medium: Dictionary = item.duplicate(true)
			for key: String in ["duration_ms", "byte_length"]:
				var value := JsonNumber.parse_index(medium.get(key))
				if value >= 0:
					medium[key] = value
			result.append(medium)
	return result
