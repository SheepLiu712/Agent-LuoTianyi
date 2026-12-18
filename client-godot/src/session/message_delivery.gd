extends RefCounted
## 本地提交、历史边界与可靠传输之间的协调；发送队列仍由 transport 持有。
signal delivery_state_changed
signal system_error_reported(code: String, id: String, detail: String)

const ModuleLogger = preload("res://src/logging/module_logger.gd")
const Transport = preload("res://src/network/websocket_transport.gd")
const HistorySync = preload("res://src/session/history_sync.gd")
const MessagePersistence = preload("res://src/session/message_persistence.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const Result = preload("res://src/domain/result.gd")
const STATUS_PENDING := "pending"
const STATUS_SENDING := "sending"
const STATUS_SENT := "sent"
const STATUS_FAILED := "failed"
const STATUS_WAITING_HISTORY := "waiting_history"
const DELIVERY_UNCERTAIN := "uncertain"
const PHASE_READY := "ready"
const CODE_CACHE_WRITE_FAILED := "CACHE_WRITE_FAILED"
const CODE_CANCELLED := "CANCELLED"
const CODE_DELIVERY_UNCERTAIN := "DELIVERY_UNCERTAIN"
const CODE_HISTORY_EPOCH_MISMATCH := "HISTORY_EPOCH_MISMATCH"
const CODE_SEND_REJECTED := "SEND_REJECTED"
const CODE_SEND_EXPIRED := "SEND_EXPIRED"

var _transport: Transport
var _history: HistorySync
var _persistence: MessagePersistence
var _logger: ClientLog
var _messages_by_id: Callable
var _connection_state: Callable
var _model_types_provider: Callable
var _is_waiting_history := false
var _pending_history: Dictionary[String, Dictionary] = {}
var _committed_local: Dictionary[String, bool] = {}
var _outgoing: Dictionary[String, Dictionary] = {}
var _delivering: Dictionary[String, bool] = {}
var _wire_ids: Dictionary[String, String] = {}
var _session_epoch := 0
var _by_id: Dictionary:
	get:
		return _messages_by_id.call()
var _state: Dictionary:
	get:
		return _connection_state.call()


func _init(
	transport: Transport,
	history: HistorySync,
	persistence: MessagePersistence,
	logger: ClientLog,
	messages_by_id: Callable,
	connection_state: Callable,
	model_types: Callable
) -> void:
	_transport = transport
	_history = history
	_persistence = persistence
	_logger = logger
	_messages_by_id = messages_by_id
	_connection_state = connection_state
	_model_types_provider = model_types


static func get_delivery_state(status: String) -> String:
	match status:
		STATUS_SENT:
			return STATUS_SENT
		STATUS_FAILED, DELIVERY_UNCERTAIN:
			return STATUS_FAILED
		_:
			return STATUS_SENDING


static func create_entry_from_message(message: Dictionary) -> Dictionary:
	if str(message.get("type", "text")) != "text":
		return {}
	return {"event": "user_text", "payload": {"message": str(message.get("text", ""))}}


func is_waiting_history() -> bool:
	return _is_waiting_history


func set_waiting_history(is_waiting: bool) -> void:
	_is_waiting_history = is_waiting


func get_pending_snapshot() -> Dictionary:
	return {
		"pending_history": _pending_history.duplicate(true),
		"committed_local": _committed_local.duplicate(true),
		"outgoing": _outgoing.duplicate(true),
		"delivering": _delivering.duplicate(true),
		"wire_ids": _wire_ids.duplicate(true),
	}


func get_pending_count() -> int:
	return _pending_history.size()


func has_pending(id: String) -> bool:
	return _pending_history.has(id)


func is_delivering(id: String) -> bool:
	return _delivering.has(id)


func get_pending_ids() -> Array[String]:
	var ids: Array[String] = []
	for key in _pending_history:
		ids.append(str(key))
	return ids


func queue_pending(id: String, entry: Dictionary, is_committed: bool = false) -> void:
	_pending_history[id] = entry.duplicate(true)
	_outgoing[id] = entry.duplicate(true)
	if is_committed:
		_committed_local[id] = true


func get_outgoing_entry(id: String) -> Dictionary:
	var entry: Variant = _outgoing.get(id, {})
	return entry.duplicate(true) if entry is Dictionary else {}


func set_outgoing_entry(id: String, entry: Dictionary) -> void:
	_outgoing[id] = entry.duplicate(true)


func get_outgoing_ids() -> Array[String]:
	var ids: Array[String] = []
	for key in _outgoing:
		ids.append(str(key))
	return ids


func resolve_wire_id(wire_id: String) -> String:
	return str(_wire_ids.get(wire_id, wire_id))


func clear_pending() -> void:
	_pending_history.clear()
	_committed_local.clear()


func erase_pending(id: String) -> void:
	_pending_history.erase(id)
	_committed_local.erase(id)


func remove_message(id: String) -> void:
	_pending_history.erase(id)
	_committed_local.erase(id)
	_outgoing.erase(id)
	_delivering.erase(id)
	for wire in _wire_ids.keys():
		if str(_wire_ids[wire]) == id:
			_wire_ids.erase(wire)


func reset_session() -> void:
	_session_epoch += 1
	_is_waiting_history = false
	_pending_history.clear()
	_committed_local.clear()
	_outgoing.clear()
	_delivering.clear()
	_wire_ids.clear()


func add_history_epoch(payload: Dictionary) -> void:
	if _history == null:
		return
	var epoch: String = _history.get_history_epoch()
	if not epoch.is_empty():
		payload["history_epoch"] = epoch


func persist_and_deliver_async(message: Dictionary, entry: Dictionary) -> void:
	var id := str(message.get("id", ""))
	var epoch := _session_epoch
	if not _is_current(epoch, id):
		return
	if _persistence != null:
		var saved: Dictionary = await _persistence.save_local_async(message.duplicate(true), entry)
		if not _is_current(epoch, id):
			return
		if not bool(saved.get("ok", false)):
			_pending_history.erase(id)
			_committed_local.erase(id)
			await mark_failed_async(message, CODE_CACHE_WRITE_FAILED)
			return
	if not _by_id.has(id) or str(message.get("status", "")) == STATUS_FAILED:
		return
	_committed_local[id] = true
	if _is_waiting_history or str(_state.get("phase", "")) != PHASE_READY:
		_pending_history[id] = entry
		if _is_waiting_history and str(message.get("status", "")) != STATUS_WAITING_HISTORY:
			message["status"] = STATUS_WAITING_HISTORY
			delivery_state_changed.emit()
		return
	_committed_local.erase(id)
	await deliver_async(message, entry)


func deliver_async(message: Dictionary, entry: Dictionary) -> void:
	var id := str(message.get("id", ""))
	var epoch := _session_epoch
	if str(message.get("status", "")) in [STATUS_SENDING, STATUS_SENT] or _delivering.has(id):
		return
	if not _by_id.has(id):
		return
	if _is_waiting_history or str(_state.get("phase", "")) != PHASE_READY:
		_pending_history[id] = entry
		_committed_local[id] = true
		return
	_delivering[id] = true
	var raw_payload: Variant = entry.get("payload")
	var payload: Dictionary = raw_payload.duplicate(true) if raw_payload is Dictionary else {}
	payload["llm_mode"] = {"types": _model_types(), "stream": true, "messages": true}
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
		await mark_failed_async(message, CODE_SEND_REJECTED)
		return
	_wire_ids[wire] = id
	message["status"] = STATUS_SENDING
	_outgoing[id] = entry
	_delivering.erase(id)
	var persisted: Dictionary = await persist_state_async(message, {"attempts_delta": 1})
	if not _is_current(epoch, id):
		return
	if not persisted.get("ok", false):
		# 帧已经交给传输层，不能让库里的 pending 在重启后再次自动发送。
		message["status"] = STATUS_FAILED
		message["code"] = CODE_DELIVERY_UNCERTAIN
		delivery_state_changed.emit()
		if not _is_current(epoch, id):
			return
		await persist_state_async(message)
		return
	delivery_state_changed.emit()


func on_transport_delivery_changed_async(wire_id: String, status: String, code: String) -> void:
	var epoch := _session_epoch
	var id := str(_wire_ids.get(wire_id, wire_id))
	var next_state := get_delivery_state(status)
	var next_code := code
	if status == DELIVERY_UNCERTAIN and next_code.is_empty():
		next_code = CODE_DELIVERY_UNCERTAIN
	_logger.record_as(
		"business",
		"message_delivery",
		{
			"reply_id": id,
			"phase": next_state,
			"code": next_code,
			"level": ModuleLogger.LEVEL_WARN if next_state == STATUS_FAILED else ModuleLogger.LEVEL_INFO
		}
	)
	_resync_stale_history(next_code)
	if not _by_id.has(id):
		return
	_by_id[id]["status"] = next_state
	_by_id[id]["code"] = next_code
	if next_state == STATUS_SENT:
		_outgoing.erase(id)
	_committed_local.erase(id)
	await persist_state_async(_by_id[id])
	if epoch != _session_epoch or not _by_id.has(id):
		return
	delivery_state_changed.emit()


func on_transport_receipt_received_async(wire_id: String, receipt: Dictionary) -> void:
	var epoch := _session_epoch
	var id := str(_wire_ids.get(wire_id, receipt.get("client_request_id", "")))
	if id.is_empty() or not _by_id.has(id):
		return
	var message: Dictionary = _by_id[id]
	message["server_uuid"] = str(receipt.get("message_uuid", ""))
	message["server_index"] = int(receipt.get("index", -1))
	message["history_epoch"] = str(receipt.get("history_epoch", ""))
	message["client_request_id"] = str(receipt.get("client_request_id", id))
	await persist_state_async(message)
	if epoch != _session_epoch or not _by_id.has(id):
		return
	delivery_state_changed.emit()


func release_pending_sends_async() -> void:
	var epoch := _session_epoch
	if _is_waiting_history or str(_state.get("phase", "")) != PHASE_READY:
		return
	var queued := _pending_history.duplicate()
	_pending_history.clear()
	for id in queued:
		# local_history_loaded 可能已经用历史窗口替换了视图；缺失条目不能按下标访问。
		if not _by_id.has(id):
			_committed_local.erase(id)
			continue
		# save_local 尚未提交：保存协程会在成功后看到 boundary 已释放并自行发送。
		if _persistence != null and not _committed_local.has(id):
			continue
		_committed_local.erase(id)
		await deliver_async(_by_id[id], queued[id])
		if epoch != _session_epoch:
			return
	delivery_state_changed.emit()


func persist_state_async(message: Dictionary, patch: Dictionary = {}) -> Dictionary:
	if _persistence == null:
		return Result.ok()
	var next := patch.duplicate(true)
	next["state"] = str(message.get("status", STATUS_PENDING))
	next["error_code"] = str(message.get("code", ""))
	next["content"] = str(message.get("text", ""))
	next["stream_complete"] = bool(message.get("stream_complete", true))
	next["server_uuid"] = str(message.get("server_uuid", ""))
	next["server_index"] = int(message.get("server_index", -1))
	next["history_epoch"] = str(message.get("history_epoch", ""))
	var epoch := _session_epoch
	var result := await _persistence.update_local_async(str(message.get("id", "")), next)
	return result if epoch == _session_epoch else Result.fail(CODE_CANCELLED)


func save_intent_async(message: Dictionary, entry: Dictionary) -> Dictionary:
	if _persistence == null:
		return Result.ok()
	var epoch := _session_epoch
	var result := await _persistence.save_local_async(message.duplicate(true), entry)
	return result if epoch == _session_epoch else Result.fail(CODE_CANCELLED)


func mark_failed_async(message: Dictionary, code: String) -> void:
	var epoch := _session_epoch
	var id := str(message.get("id", ""))
	message["status"] = STATUS_FAILED
	message["code"] = code
	delivery_state_changed.emit()
	if not _is_current(epoch, id):
		return
	await persist_state_async(message)
	if epoch != _session_epoch or not _by_id.has(id):
		return


func retry_message_async(id: String) -> bool:
	if not _by_id.has(id):
		return false
	var message: Dictionary = _by_id[id]
	var epoch := _session_epoch
	if str(message.get("id_source", "")) != "local" or str(message.get("status", "")) != STATUS_FAILED:
		return false
	var entry: Dictionary = _outgoing.get(id, create_entry_from_message(message))
	if not entry.has("event"):
		return false
	_outgoing[id] = entry
	message["code"] = ""
	message["status"] = STATUS_WAITING_HISTORY if _is_waiting_history else STATUS_PENDING
	if _is_waiting_history:
		_pending_history[id] = entry
	delivery_state_changed.emit()
	if not _is_current(epoch, id):
		return false
	var saved := await save_intent_async(message, entry)
	if not _is_current(epoch, id):
		return false
	if not bool(saved.get("ok", false)):
		_pending_history.erase(id)
		_committed_local.erase(id)
		await mark_failed_async(message, str(saved.get("code", CODE_CACHE_WRITE_FAILED)))
		return false
	if _is_waiting_history:
		_committed_local[id] = true
		delivery_state_changed.emit()
		return true
	# boundary 在写库期间释放时由本协程补发，未提交记录不会被 release 提前发送。
	_pending_history.erase(id)
	_committed_local.erase(id)
	await deliver_async(message, entry)
	return _is_current(epoch, id)


func _is_current(epoch: int, id: String) -> bool:
	return epoch == _session_epoch and _by_id.has(id)


func _model_types() -> Array[String]:
	var types: Array[String] = []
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
