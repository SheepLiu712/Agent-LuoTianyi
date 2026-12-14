extends RefCounted
## 管理发送意图和落库顺序。按 ID 读取时间线的只读行，通过信号报告变化，可靠重发由传输层负责。
signal status_reported(id: String, state: DeliveryState)
signal receipt_reported(id: String, receipt: Dictionary)
signal local_queued(message: Dictionary)
signal image_queued(id: String, bytes: PackedByteArray)
signal processing_failed(id: String, code: String)
signal retry_requested(id: String, waiting: bool)
signal system_error_reported(code: String, id: String, detail: String)

const ModuleLogger = preload("res://src/logging/module_logger.gd")
const Defaults = preload("res://src/network/network_defaults.gd")
const Attachment = preload("res://src/media/image_attachment.gd")
const Transport = preload("res://src/network/websocket_transport.gd")
const HistorySync = preload("res://src/session/history_sync.gd")
const MessagePersistence = preload("res://src/session/message_persistence.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const Result = preload("res://src/domain/result.gd")
const ChatMessage = preload("res://src/domain/chat_message.gd")
const DeliveryState = preload("res://src/domain/delivery_state.gd")
const MessageIdentity = preload("res://src/domain/message_identity.gd")
const PHASE_READY := "ready"
const CODE_CANCELLED := "CANCELLED"
const CODE_HISTORY_EPOCH_MISMATCH := "HISTORY_EPOCH_MISMATCH"
const CODE_SEND_REJECTED := "SEND_REJECTED"
const CODE_IMAGE_DIMENSIONS := "IMAGE_DIMENSIONS"
const CODE_IMAGE_FORMAT := "IMAGE_FORMAT"
const CODE_IMAGE_TOO_LARGE := "IMAGE_TOO_LARGE"
const CODE_INVALID_IMAGE := "INVALID_IMAGE"
const MAX_PENDING_HISTORY := 128
const PAYLOAD_ENVELOPE_BYTES := 1024
const MAX_PAYLOAD_BYTES := Defaults.MAX_PACKET_BYTES - PAYLOAD_ENVELOPE_BYTES

var _transport: Transport
var _history: HistorySync
var _persistence: MessagePersistence
var _logger: ClientLog
var _read_message: Callable
var _model_types_provider: Callable
var _is_waiting_history := false
# 等待历史或重连的 ID 按入队顺序排列，值表示发送意图是否已落库。载荷只保存在 _outgoing。
var _pending: Dictionary[String, bool] = {}
var _outgoing: Dictionary[String, Dictionary] = {}
var _delivering: Dictionary[String, bool] = {}
var _wire_ids: Dictionary[String, String] = {}
var _session_epoch := 0


func _init(
	transport: Transport,
	history: HistorySync,
	persistence: MessagePersistence,
	logger: ClientLog,
	read_message: Callable,
	model_types: Callable
) -> void:
	_transport = transport
	_history = history
	_persistence = persistence
	_logger = logger
	_read_message = read_message
	_model_types_provider = model_types


static func get_delivery_state(status: String) -> String:
	return DeliveryState.from_transport(status).status


static func create_entry_from_message(message: Dictionary) -> Dictionary:
	if str(message.get("type", "text")) != "text":
		return {}
	return {"event": "user_text", "payload": {"message": str(message.get("text", ""))}}


func set_waiting_history(is_waiting: bool) -> void:
	_is_waiting_history = is_waiting


func release_history_boundary() -> void:
	_is_waiting_history = false
	release_pending_sends_async()


func send_text(text: String) -> String:
	var message := ChatMessage.local(ChatMessage.Kind.TEXT, text, _is_waiting_history)
	return _enqueue(message, "user_text", {"message": text})


func send_image(bytes: PackedByteArray, mime: String) -> String:
	var attachment := Attachment.decode_bytes(bytes, mime)
	if not attachment.get("ok", false):
		var code := str(attachment.get("code", CODE_INVALID_IMAGE))
		_system_error(code, "", _attachment_error_detail(code))
		return ""
	var image_bytes: PackedByteArray = attachment.get("bytes", PackedByteArray())
	var message := ChatMessage.local(ChatMessage.Kind.IMAGE, "", _is_waiting_history)
	var id := _enqueue(message, "user_image", {
		"image_base64": Marshalls.raw_to_base64(image_bytes), "mime_type": str(attachment.get("mime", "")),
	})
	if not id.is_empty():
		image_queued.emit(id, image_bytes)
	return id


func _attachment_error_detail(code: String) -> String:
	match code:
		CODE_IMAGE_TOO_LARGE:
			return "image exceeds the %s byte attachment limit" % Attachment.MAX_BYTES
		CODE_IMAGE_FORMAT:
			return "unsupported image format"
		CODE_IMAGE_DIMENSIONS:
			return "image dimensions exceed the attachment limits"
		CODE_INVALID_IMAGE:
			return "image could not be decoded"
	return "image attachment rejected: %s" % code


func _enqueue(message: ChatMessage, event: String, payload: Dictionary) -> String:
	if _is_waiting_history and not _can_queue(payload):
		return ""
	var id := message.identity.id
	var entry := {"event": event, "payload": payload}
	# 气泡创建时，图片预览已经可以按本地 ID 读取待发内容。
	_outgoing[id] = entry
	if _is_waiting_history:
		_pending[id] = false
	local_queued.emit(message.to_dict())
	if _message(id).is_empty():
		remove_message(id)
		return ""
	_logger.record_as("business", "message_queued", {"reply_id": id, "phase": "queued", "code": "OK"})
	_logger.record_as("system", "state_snapshot", {
		"level": ModuleLogger.LEVEL_DEBUG,
		"data": {
			"kind": ChatMessage.Kind.keys()[message.kind].to_lower(), "text_chars": message.text.length(),
			"has_image": message.kind == ChatMessage.Kind.IMAGE,
		},
	})
	persist_and_deliver_async(id, entry)
	return id


func _can_queue(payload: Dictionary) -> bool:
	if _pending.size() >= MAX_PENDING_HISTORY:
		_system_error(CODE_SEND_REJECTED, "", "waiting-history queue is full (%s messages)" % MAX_PENDING_HISTORY)
		return false
	var text: Variant = payload.get("message")
	if text is String and text.to_utf8_buffer().size() > MAX_PAYLOAD_BYTES:
		_system_error(CODE_SEND_REJECTED, "", "message exceeds the %s byte payload limit" % MAX_PAYLOAD_BYTES)
		return false
	return true


## 仅恢复已落库的发送意图，失败记录留给用户手动重试。
func adopt_restored_local(messages: Array[Dictionary]) -> void:
	for message in messages:
		var id := str(message.get("id", ""))
		var entry: Variant = message.get("payload", {})
		if not entry is Dictionary or not entry.has("event") or _message(id).get("id_source") != MessageIdentity.LOCAL:
			continue
		_outgoing[id] = entry.duplicate(true)
		if _can_send(id):
			_pending[id] = true


func cancel_outgoing() -> void:
	for id: String in _outgoing.keys():
		if _can_send(id):
			mark_failed_async(id, CODE_CANCELLED)
	_pending.clear()


func on_processing_failed(id: String, payload: Dictionary) -> void:
	var code := str(payload.get("code", "PROCESSING_FAILED"))
	if id.is_empty():
		_system_error(code, "", "")
		return
	processing_failed.emit(id, code)
	persist_state_async(id)


## 退出账号前将尚未获得发送机会的消息持久化为失败，避免重启后误发。
func fail_pending_history() -> void:
	for id: String in _pending.keys():
		_pending.erase(id)
		mark_failed_async(id, "SEND_CANCELLED")


func pending_image(id: String) -> String:
	return str(_outgoing.get(id, {}).get("payload", {}).get("image_base64", ""))


func remove_message(id: String) -> void:
	_pending.erase(id)
	_outgoing.erase(id)
	_delivering.erase(id)
	for wire in _wire_ids.keys():
		if str(_wire_ids[wire]) == id:
			_wire_ids.erase(wire)


func reset_session() -> void:
	_session_epoch += 1
	_is_waiting_history = false
	_pending.clear()
	_outgoing.clear()
	_delivering.clear()
	_wire_ids.clear()


func add_history_epoch(payload: Dictionary) -> void:
	if _history == null:
		return
	var epoch: String = _history.get_history_epoch()
	if not epoch.is_empty():
		payload["history_epoch"] = epoch


func persist_and_deliver_async(id: String, entry: Dictionary) -> void:
	var epoch := _session_epoch
	if not _is_current(epoch, id):
		return
	if _persistence != null:
		var saved: Dictionary = await _persistence.save_local_async(_message(id), entry)
		if not _is_current(epoch, id):
			return
		if not bool(saved.get("ok", false)):
			_pending.erase(id)
			await mark_failed_async(id, DeliveryState.CODE_CACHE_WRITE_FAILED)
			return
	await deliver_async(id, entry)


func deliver_async(id: String, entry: Dictionary) -> void:
	var epoch := _session_epoch
	if _delivering.has(id) or not _can_send(id):
		return
	if _is_waiting_history or _transport.get_state().get("phase") != PHASE_READY:
		_pending[id] = true
		if _is_waiting_history:
			status_reported.emit(id, DeliveryState.queued(true))
		return
	_pending.erase(id)
	_delivering[id] = true
	var raw_payload: Variant = entry.get("payload")
	var payload: Dictionary = raw_payload.duplicate(true) if raw_payload is Dictionary else {}
	payload["llm_mode"] = {"types": _model_types(), "stream": true}
	add_history_epoch(payload)
	var wire: String = _transport.send_event(str(entry.get("event", "")), payload, true, false, id)
	if wire.is_empty():
		_delivering.erase(id)
		_system_error(
			CODE_SEND_REJECTED,
			"",
			(
				"transport rejected %s (state %s)"
				% [str(entry.get("event", "")), str(_transport.get_state().get("code", ""))]
			)
		)
		await mark_failed_async(id, CODE_SEND_REJECTED)
		return
	if not _is_current(epoch, id):
		return
	_wire_ids[wire] = id
	_delivering.erase(id)
	status_reported.emit(id, DeliveryState.new(DeliveryState.SENDING))
	if not _is_current(epoch, id):
		return
	var persisted := await persist_state_async(id, {"attempts_delta": 1})
	if persisted.get("ok", false) or not _is_current(epoch, id):
		return
	if _message(id).get("status") == DeliveryState.SENDING:
		await mark_failed_async(id, DeliveryState.CODE_UNCERTAIN)


func on_transport_delivery_changed_async(wire_id: String, status: String, code: String) -> void:
	var epoch := _session_epoch
	var id := str(_wire_ids.get(wire_id, wire_id))
	var next := DeliveryState.from_transport(status, code)
	_logger.record_as(
		"business",
		"message_delivery",
		{
			"reply_id": id,
			"phase": next.status,
			"code": next.code,
			"level": ModuleLogger.LEVEL_WARN if next.status == DeliveryState.FAILED else ModuleLogger.LEVEL_INFO
		}
	)
	_resync_stale_history(next.code)
	if not _is_current(epoch, id):
		return
	if next.status == DeliveryState.SENT:
		_outgoing.erase(id)
	_pending.erase(id)
	status_reported.emit(id, next)
	if _is_current(epoch, id):
		await persist_state_async(id)


func on_transport_receipt_received_async(wire_id: String, receipt: Dictionary) -> void:
	var epoch := _session_epoch
	var id := str(_wire_ids.get(wire_id, receipt.get("client_request_id", "")))
	if id.is_empty() or not _is_current(epoch, id):
		return
	receipt_reported.emit(id, receipt)
	if _is_current(epoch, id):
		await persist_state_async(id)


func release_pending_sends_async() -> void:
	var epoch := _session_epoch
	if _is_waiting_history or _transport.get_state().get("phase") != PHASE_READY:
		return
	for id: String in _pending.keys():
		# 等待上一条写盘期间，下一条可能已对账移除。未提交的由保存协程自行放行。
		if not _pending.get(id, false):
			continue
		await deliver_async(id, _outgoing[id])
		if epoch != _session_epoch:
			return


func persist_state_async(id: String, patch: Dictionary = {}) -> Dictionary:
	if _persistence == null:
		return Result.ok()
	var model := ChatMessage.from_dict(_message(id))
	var next := model.to_local_patch()
	next.merge(patch.duplicate(true))
	var epoch := _session_epoch
	var result := await _persistence.update_local_async(model.identity.id, next)
	return result if epoch == _session_epoch else Result.fail(CODE_CANCELLED)


func save_intent_async(id: String, entry: Dictionary) -> Dictionary:
	if _persistence == null:
		return Result.ok()
	var epoch := _session_epoch
	var result := await _persistence.save_local_async(_message(id), entry)
	return result if epoch == _session_epoch else Result.fail(CODE_CANCELLED)


func mark_failed_async(id: String, code: String) -> void:
	var epoch := _session_epoch
	status_reported.emit(id, DeliveryState.new(DeliveryState.FAILED, code))
	if _is_current(epoch, id):
		await persist_state_async(id)


func retry_message_async(id: String) -> bool:
	var message := _message(id)
	var epoch := _session_epoch
	if not ChatMessage.from_dict(message).can_retry():
		return false
	var entry: Dictionary = _outgoing.get(id, create_entry_from_message(message))
	if not entry.has("event"):
		return false
	_outgoing[id] = entry
	if _is_waiting_history:
		_pending[id] = false
	retry_requested.emit(id, _is_waiting_history)
	if epoch != _session_epoch or not _can_send(id):
		return false
	var saved := await save_intent_async(id, entry)
	if epoch != _session_epoch or not _can_send(id):
		return false
	if not bool(saved.get("ok", false)):
		_pending.erase(id)
		await mark_failed_async(id, str(saved.get("code", DeliveryState.CODE_CACHE_WRITE_FAILED)))
		return false
	await deliver_async(id, entry)
	return _is_current(epoch, id)


func _is_current(epoch: int, id: String) -> bool:
	return epoch == _session_epoch and _message(id).get("id_source") == MessageIdentity.LOCAL


func _message(id: String) -> Dictionary:
	return _read_message.call(id)


func _can_send(id: String) -> bool:
	var message := _message(id)
	return message.get("id_source") == MessageIdentity.LOCAL and message.get("status") in [
		DeliveryState.PENDING, DeliveryState.WAITING_HISTORY,
	]


func _model_types() -> Array[String]:
	var types: Array[String] = []
	if not _model_types_provider.is_valid():
		return types
	var values: Variant = _model_types_provider.call()
	if values is Array:
		for value in values:
			if value is String:
				types.append(value)
	return types


func _system_error(code: String, id: String, detail: String) -> void:
	system_error_reported.emit(code, id, detail)


func _resync_stale_history(code: String) -> void:
	if code == CODE_HISTORY_EPOCH_MISMATCH and _history != null:
		_history.resync()
