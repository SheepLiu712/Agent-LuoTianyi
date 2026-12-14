extends RefCounted
## 聊天持久化门面：先提交本地尾部，再放行网络发送。
## 所有写入都登记到同一队列；flush 等待队列与数据库屏障，并只报告本轮丢弃数。

const Result = preload("res://src/domain/result.gd")
const MessageTime = preload("res://src/domain/message_time.gd")
const ScopeSession = preload("res://src/storage/scope_session.gd")
const SQLiteWorker = preload("res://src/storage/sqlite_worker.gd")
const StorageTicket = preload("res://src/storage/sqlite_worker.gd").Ticket
const DEFAULT_LIMIT := 30
const CODE_STORAGE_UNAVAILABLE := "STORAGE_UNAVAILABLE"
const CODE_CACHE_WRITE_FAILED := "CACHE_WRITE_FAILED"
const CODE_LOCAL_MESSAGE_MISSING := "LOCAL_MESSAGE_MISSING"
const ROLE_USER := "user"
const ROLE_AGENT := "agent"
const ROLE_ASSISTANT := "assistant"

var _scope_session: ScopeSession
var _pending_tickets: Array[StorageTicket] = []
var _discarded := 0


func _init(scope_session: ScopeSession = null) -> void:
	_scope_session = scope_session


func is_open() -> bool:
	return _scope_session != null and _scope_session.is_open()


func open_scope_async(root: String, account_scope: String) -> Dictionary:
	if _scope_session == null:
		return Result.fail(CODE_STORAGE_UNAVAILABLE)
	return await _scope_session.ensure_open_async(root, account_scope)


func clear_history_async() -> Dictionary:
	return await _submit_write_async(SQLiteWorker.OP_CLEAR_HISTORY, {})


func reset_epoch(root: String, scope: String) -> int:
	return -1 if _scope_session == null else _scope_session.reset_epoch(root, scope)


func reset_scope_async(expected_epoch: int = -1) -> Dictionary:
	if _scope_session == null:
		return Result.fail(CODE_STORAGE_UNAVAILABLE)
	return await _scope_session.reset_scope_async(expected_epoch)


func read_latest_async(limit: int = DEFAULT_LIMIT) -> Dictionary:
	return await _read_async(SQLiteWorker.OP_READ_LATEST, {"limit": limit})


func read_before_async(anchor_id: String, limit: int = DEFAULT_LIMIT) -> Dictionary:
	return await _read_async(SQLiteWorker.OP_READ_BEFORE, {"anchor_id": anchor_id, "limit": limit})


func read_sync_state_async() -> Dictionary:
	return await _read_async(SQLiteWorker.OP_READ_SYNC_STATE, {})


func apply_history_state_async(state: Dictionary) -> Dictionary:
	return await _submit_write_async(SQLiteWorker.OP_APPLY_HISTORY_STATE, {"state": state.duplicate(true)})


## 本地尾部提交成功后，调用方才能放行网络发送。
func save_local_async(message: Dictionary, entry: Dictionary = {}) -> Dictionary:
	return await _submit_write_async(
		SQLiteWorker.OP_SAVE_LOCAL,
		{
			"message": message.duplicate(true),
			"entry": entry.duplicate(true),
		}
	)


func update_local_async(message_id: String, patch: Dictionary) -> Dictionary:
	var result: Dictionary = await _submit_write_async(
		SQLiteWorker.OP_UPDATE_LOCAL,
		{
			"message_id": message_id,
			"patch": patch.duplicate(true),
		}
	)
	# committed 先落库会删掉本地副本，投递回执随后仍可能补写状态。
	# 行已不存在说明这次补写已无意义，按幂等成功处理，避免污染 ERROR 与退出丢弃计数。
	if not bool(result.get("ok", false)) and str(result.get("code", "")) == CODE_LOCAL_MESSAGE_MISSING:
		return Result.ok({"missing": true})
	return result


func delete_local_async(message_id: String) -> Dictionary:
	return await _submit_write_async(SQLiteWorker.OP_DELETE_LOCAL, {"message_id": message_id})


## 历史页必须等结果：写失败时调用方不得推进游标。
func save_page_async(page: Dictionary, context: Dictionary) -> Dictionary:
	return await _submit_write_async(
		SQLiteWorker.OP_SAVE_PAGE,
		{
			"page": page.duplicate(true),
			"context": context.duplicate(true),
		}
	)


func apply_committed_async(item: Dictionary, expected_epoch: String = "") -> Dictionary:
	if not is_open():
		return Result.ok({"removed": []})
	return await _submit_write_async(
		SQLiteWorker.OP_APPLY_COMMITTED,
		{
			"item": item.duplicate(true),
			"history_epoch": expected_epoch,
		}
	)


## 流式正文使用节流写；失败由关闭屏障统一报告。
func save_live(message: Dictionary) -> void:
	if not is_open():
		return
	_track_ticket(
		(
			_scope_session
			. submit_ticket(
				SQLiteWorker.OP_SAVE_LOCAL,
				{
					"message": message.duplicate(true),
					"entry": {},
				}
			)
		)
	)


func flush_async() -> Dictionary:
	if not is_open():
		return Result.fail(CODE_STORAGE_UNAVAILABLE)
	while true:
		await _drain_pending_async()
		var flushed: Dictionary = await _scope_session.submit_async(SQLiteWorker.OP_FLUSH, {})
		if not bool(flushed.get("ok", false)):
			return flushed
		if _pending_tickets.is_empty():
			break
	var dropped := _discarded
	_discarded = 0
	if dropped > 0:
		return Result.fail(CODE_CACHE_WRITE_FAILED, "Pending message writes were discarded", {"dropped": dropped})
	return Result.ok({"dropped": 0})


func unsaved_count() -> int:
	return _pending_tickets.size()


func _submit_write_async(operation: String, payload: Dictionary) -> Dictionary:
	if not is_open():
		return Result.fail(CODE_STORAGE_UNAVAILABLE)
	var ticket: StorageTicket = _scope_session.submit_ticket(operation, payload)
	_track_ticket(ticket)
	if ticket == null:
		return Result.fail(CODE_STORAGE_UNAVAILABLE)
	return await ticket.wait_async()


func _track_ticket(ticket: StorageTicket) -> void:
	if ticket == null:
		_discarded += 1
		return
	_pending_tickets.append(ticket)
	if ticket.is_done:
		_on_ticket_resolved(ticket.result, ticket)
	else:
		ticket.resolved.connect(_on_ticket_resolved.bind(ticket), CONNECT_ONE_SHOT)


func _on_ticket_resolved(result: Dictionary, ticket: StorageTicket) -> void:
	_pending_tickets.erase(ticket)
	if not bool(result.get("ok", false)):
		_discarded += 1


func _drain_pending_async() -> void:
	while not _pending_tickets.is_empty():
		var ticket: StorageTicket = _pending_tickets[0]
		await ticket.wait_async()


func _read_async(operation: String, payload: Dictionary) -> Dictionary:
	if not is_open():
		return Result.fail(CODE_STORAGE_UNAVAILABLE)
	var result: Dictionary = await _scope_session.submit_async(operation, payload)
	if not bool(result.get("ok", false)):
		return result
	var raw: Variant = result.get("data")
	var data: Dictionary = raw if raw is Dictionary else {}
	# 同步状态的标量/状态字段完整保留，消息正文只转换一次。
	var meta := data.duplicate()
	meta.erase("messages")
	meta = meta.duplicate(true)
	return (
		Result
		. ok(
			{
				"messages": _convert_rows(data.get("messages", [])),
				"revision": int(meta.get("revision", 0)),
				"meta": meta,
			}
		)
	)


func _convert_rows(rows: Variant) -> Array[Dictionary]:
	var messages: Array[Dictionary] = []
	if rows is Array:
		for row in rows:
			if row is Dictionary:
				messages.append(_row_to_message(row))
	return messages


func _row_to_message(row: Dictionary) -> Dictionary:
	var is_local := row.get("local_seq") != null
	var role := str(row.get("role", ROLE_USER))
	if role == ROLE_AGENT:
		role = ROLE_ASSISTANT
	var message: Dictionary = {
		"id": str(row.get("id", "")),
		"id_source": "local" if is_local else "server",
		"origin": "local" if is_local else "history",
		"role": role,
		"type": str(row.get("kind", "text")),
		"text": str(row.get("content", "")),
		"timestamp": MessageTime.format_display_text(int(row.get("sent_ts_ms", 0))),
		"status": str(row.get("state", "received")) if is_local else "received",
		"code": str(row.get("error_code", "")),
		"stream_complete": bool(row.get("stream_complete", true)),
		"restored": true,
		"server_index": int(row.get("server_index", -1)),
		"history_epoch": str(row.get("history_epoch", "")),
		"client_request_id": str(row.get("id" if is_local else "client_request_id", "")),
	}
	if is_local:
		message["origin"] = "live" if role == ROLE_ASSISTANT else "local"
		message["payload"] = _parse_payload(row.get("payload_json"))
		message["local_seq"] = int(row.get("local_seq", 0))
		message["attempts"] = int(row.get("attempts", 0))
		message["server_uuid"] = str(row.get("server_uuid", ""))
	else:
		message["index"] = int(row.get("server_index", -1))
		message["user_id"] = str(row.get("user_id", ""))
		message["character_id"] = str(row.get("character_id", ""))
		var media: Variant = JSON.parse_string(str(row.get("media_json", "[]")))
		message["media"] = media if media is Array else []
	return message


func _parse_payload(raw: Variant) -> Dictionary:
	if not raw is String or str(raw).is_empty():
		return {}
	var parsed: Variant = JSON.parse_string(raw)
	return parsed if parsed is Dictionary else {}
