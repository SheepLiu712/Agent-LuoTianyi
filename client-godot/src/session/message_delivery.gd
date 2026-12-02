extends RefCounted
## 本地提交、历史边界与可靠传输之间的协调；发送队列仍由 transport 持有。
signal changed
signal system_error(code: String, id: String, detail: String)
var _transport: Node
var _history: Node
var _persistence: RefCounted
var _logger: RefCounted
var _messages_by_id: Callable
var _connection_state: Callable
var _model_types_provider: Callable
var _waiting_history := false
var _pending_history: Dictionary = {}
var _committed_local: Dictionary = {}
var _outgoing: Dictionary = {}
var _delivering: Dictionary = {}
var _wire_ids: Dictionary = {}
var _by_id: Dictionary:
	get: return _messages_by_id.call()
var _state: Dictionary:
	get: return _connection_state.call()

func _init(transport: Node, history: Node, persistence: RefCounted, logger: RefCounted, messages_by_id: Callable, connection_state: Callable, model_types: Callable) -> void:
	_transport = transport
	_history = history
	_persistence = persistence
	_logger = logger
	_messages_by_id = messages_by_id
	_connection_state = connection_state
	_model_types_provider = model_types

func _model_types() -> Array:
	return _model_types_provider.call()

func _system_error(code: String, id: String, detail: String) -> void:
	system_error.emit(code, id, detail)

func _add_history_epoch(payload: Dictionary) -> void:
	if _history == null or not _history.has_method("get_history_epoch"):
		return
	var epoch: String = _history.get_history_epoch()
	if not epoch.is_empty():
		payload["history_epoch"] = epoch


func _persist_and_deliver(message: Dictionary, entry: Dictionary) -> void:
	var id := str(message.id)
	if _persistence != null:
		var saved: Dictionary = await _persistence.save_local(message.duplicate(true), entry)
		if not saved.ok:
			_pending_history.erase(id)
			_committed_local.erase(id)
			_mark_failed(message, "CACHE_WRITE_FAILED")
			return
	if not _by_id.has(id) or message.status == "failed":
		return
	_committed_local[id] = true
	if _waiting_history or _state.phase != "ready":
		_pending_history[id] = entry
		if _waiting_history and message.status != "waiting_history":
			message.status = "waiting_history"
			changed.emit()
		return
	_committed_local.erase(id)
	await _deliver(message, entry)


func _deliver(message: Dictionary, entry: Dictionary) -> void:
	var id := str(message.id)
	if message.status in ["sending", "sent"] or _delivering.has(id):
		return
	if not _by_id.has(id):
		return
	if _waiting_history or _state.phase != "ready":
		_pending_history[id] = entry
		_committed_local[id] = true
		return
	_delivering[id] = true
	var payload: Dictionary = entry.get("payload", {}).duplicate(true)
	payload["llm_mode"] = {"types": _model_types(), "stream": true}
	_add_history_epoch(payload)
	var wire: String = _transport.send_event(str(entry.get("event", "")), payload, true, false, id)
	if wire.is_empty():
		_delivering.erase(id)
		_system_error("SEND_REJECTED", "", "transport rejected %s (state %s)" % [
			str(entry.get("event", "")), str(_transport.get_state().get("code", ""))])
		_mark_failed(message, "SEND_REJECTED")
		return
	_wire_ids[wire] = id
	message.status = "sending"
	_outgoing[id] = entry
	_delivering.erase(id)
	var persisted: Dictionary = await _persist_state(message, {"attempts_delta": 1})
	if not persisted.ok:
		# 帧已经交给传输层，不能让库里的 pending 在重启后再次自动发送。
		message.status = "failed"
		message.code = "DELIVERY_UNCERTAIN"
		changed.emit()
		await _persist_state(message)
		return
	changed.emit()


func _delivery_changed(wire_id: String, status: String, code: String) -> void:
	var id := str(_wire_ids.get(wire_id, wire_id))
	var next_state := _delivery_state(status)
	var next_code := code
	if status == "uncertain" and next_code.is_empty():
		next_code = "DELIVERY_UNCERTAIN"
	_logger.record_as("business", "message_delivery", {"reply_id":id,"phase":next_state,"code":next_code,
		"level":"WARN" if next_state == "failed" else "INFO"})
	_resync_stale_history(next_code)
	if not _by_id.has(id):
		return
	_by_id[id].status = next_state
	_by_id[id].code = next_code
	if next_state == "sent":
		_outgoing.erase(id)
	_committed_local.erase(id)
	_persist_state(_by_id[id])
	changed.emit()


func _resync_stale_history(code: String) -> void:
	if code == "HISTORY_EPOCH_MISMATCH" and _history != null and _history.has_method("resync"):
		_history.resync()


func _receipt_received(wire_id: String, receipt: Dictionary) -> void:
	var id := str(_wire_ids.get(wire_id, receipt.get("client_request_id", "")))
	if id.is_empty() or not _by_id.has(id):
		return
	var message: Dictionary = _by_id[id]
	message.server_uuid = str(receipt.get("message_uuid", ""))
	message.server_index = int(receipt.get("index", -1))
	message.history_epoch = str(receipt.get("history_epoch", ""))
	message.client_request_id = str(receipt.get("client_request_id", id))
	message.duplicate = bool(receipt.get("duplicate", false))
	_persist_state(message)
	changed.emit()


static func _delivery_state(status: String) -> String:
	match status:
		"sent":
			return "sent"
		"failed", "uncertain":
			return "failed"
		_:
			return "sending"


func _release_pending_sends() -> void:
	if _waiting_history or _state.phase != "ready":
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
		await _deliver(_by_id[id], queued[id])
	changed.emit()


func _persist_state(message: Dictionary, patch: Dictionary = {}) -> Dictionary:
	var ok := {"ok": true, "code": "OK", "data": {}}
	if _persistence == null:
		return ok
	var next := patch.duplicate(true)
	next["state"] = str(message.get("status", "pending"))
	next["error_code"] = str(message.get("code", ""))
	next["content"] = str(message.get("text", ""))
	next["stream_complete"] = bool(message.get("stream_complete", true))
	next["server_uuid"] = str(message.get("server_uuid", ""))
	next["server_index"] = int(message.get("server_index", -1))
	next["history_epoch"] = str(message.get("history_epoch", ""))
	return await _persistence.update_local(str(message.id), next)


func _save_intent(message: Dictionary, entry: Dictionary) -> Dictionary:
	if _persistence == null:
		return {"ok": true, "code": "OK", "data": {}}
	return await _persistence.save_local(message.duplicate(true), entry)


func _mark_failed(message: Dictionary, code: String) -> void:
	message.status = "failed"
	message.code = code
	changed.emit()
	_persist_state(message)


func retry_message(id: String) -> bool:
	if not _by_id.has(id):
		return false
	var message: Dictionary = _by_id[id]
	if str(message.get("id_source", "")) != "local" or str(message.get("status", "")) != "failed":
		return false
	var entry: Variant = _outgoing.get(id, _entry_from_message(message))
	if not entry is Dictionary or not entry.has("event"):
		return false
	_outgoing[id] = entry
	message.code = ""
	if _waiting_history:
		message.status = "waiting_history"
		_pending_history[id] = entry
		changed.emit()
		var queued: Dictionary = await _save_intent(message, entry)
		if not queued.ok:
			_pending_history.erase(id)
			_committed_local.erase(id)
			_mark_failed(message, str(queued.code))
			return false
		if not _waiting_history:
			# boundary 在保存期间释放，而这条记录当时还没提交；现在补发。
			_committed_local.erase(id)
			await _deliver(message, entry)
			return true
		_committed_local[id] = true
		changed.emit()
		return true
	message.status = "pending"
	changed.emit()
	var saved: Dictionary = await _save_intent(message, entry)
	if not saved.ok:
		_mark_failed(message, str(saved.code))
		return false
	await _deliver(message, entry)
	return true


static func _entry_from_message(message: Dictionary) -> Dictionary:
	if str(message.get("type", "text")) != "text":
		return {}
	return {"event": "user_text", "payload": {"message": str(message.get("text", ""))}}
