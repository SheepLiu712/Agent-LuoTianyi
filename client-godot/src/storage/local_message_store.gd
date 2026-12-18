extends RefCounted
## 本地尾部消息存储：待发/流式/失败的本地行 CRUD。
## 同时提供服务器确认后的本地副本清除；所有写操作都在调用方开启的单事务里完成。

const Schema = preload("res://src/storage/local_database_schema.gd")
const MessageTime = preload("res://src/domain/message_time.gd")
const SqliteStatementExecutor = preload("res://src/storage/sqlite_statement_executor.gd")

const ROLES := ["agent", "user", "system"]
const KINDS := ["text", "image", "sing", "cmd", "audio", "call", "voice_call"]
const STATES := ["waiting_history", "pending", "sending", "sent", "failed", "received"]

var _access: SqliteStatementExecutor


func _init(access: SqliteStatementExecutor) -> void:
	_access = access


## 本地尾部插入或更新。entry 是 {event, payload}，供重启后继续发送。
func save_local(message: Dictionary, entry: Dictionary = {}) -> Dictionary:
	var valid := _valid_local(message)
	if not valid.ok:
		return valid
	# 正式消息可能先于播放队列中的正文到达。迟到的分片不能重建本地尾部。
	if _role_of(message) == "agent":
		var confirmed: Dictionary = _access.query(Schema.HAS_AGENT_MESSAGE, [message.id])
		if not confirmed.ok:
			return confirmed
		if not _access.get_first_row(confirmed).is_empty():
			return _success()
	var existing_result: Dictionary = _access.query(
		Schema.READ_LOCAL_BY_ID, [str(message.get("id", ""))]
	)
	if not existing_result.ok:
		return existing_result
	var existing: Dictionary = _access.get_first_row(existing_result)
	var payload_json := (
		JSON.stringify(entry)
		if not entry.is_empty()
		else str(existing.get("payload_json", ""))
	)
	var row := _local_row(message, existing, payload_json)
	if existing.is_empty():
		return _insert_local(str(message.get("id", "")), row)
	return _update_local_row(
		str(message.get("id", "")), row, int(existing.get("local_seq", 0))
	)


## 局部更新：未出现的字段保持原值。attempts_delta 用于累计发送尝试。
func update_local(message_id: String, patch: Dictionary) -> Dictionary:
	if message_id.is_empty():
		return _failure("INVALID_INPUT")
	var existing_result: Dictionary = _access.query(Schema.READ_LOCAL_BY_ID, [message_id])
	if not existing_result.ok:
		return existing_result
	var existing: Dictionary = _access.get_first_row(existing_result)
	if existing.is_empty():
		# 正式提交已移除用户回显时，迟到的回执没有状态需要补写。
		var confirmed: Dictionary = _access.query(Schema.HAS_USER_REQUEST, [message_id])
		if not confirmed.ok:
			return confirmed
		if not _access.get_first_row(confirmed).is_empty():
			return _success({"missing": true})
		return _failure("LOCAL_MESSAGE_MISSING")
	if patch.has("state") and not str(patch.get("state", "")) in STATES:
		return _failure("INVALID_INPUT")
	var merged := {
		"role": str(existing.get("role", "user")),
		"kind": str(existing.get("kind", "text")),
		"content": str(patch.get("content", existing.get("content", ""))),
		"sent_ts_ms": int(patch.get("sent_ts_ms", existing.get("sent_ts_ms", 0))),
		"state": str(patch.get("state", existing.get("state", "pending"))),
		"error_code": str(patch.get("error_code", existing.get("error_code", ""))),
		"stream_complete": bool(
			patch.get("stream_complete", int(existing.get("stream_complete", 1)) == 1)
		),
		"payload_json": str(patch.get("payload_json", existing.get("payload_json", ""))),
		"attempts": int(existing.get("attempts", 0)) + int(patch.get("attempts_delta", 0)),
		"server_uuid": str(patch.get("server_uuid", existing.get("server_uuid", ""))),
		"server_index": int(patch.get("server_index", existing.get("server_index", -1))),
		"history_epoch": str(patch.get("history_epoch", existing.get("history_epoch", ""))),
	}
	var updated: Dictionary = _access.execute(Schema.UPDATE_LOCAL_FULL, [
		merged.get("role", "user"),
		merged.get("kind", "text"),
		merged.get("content", ""),
		merged.get("sent_ts_ms", 0),
		merged.get("state", "pending"),
		merged.get("error_code", ""),
		1 if bool(merged.get("stream_complete", false)) else 0,
		merged.get("payload_json", ""),
		merged.get("attempts", 0),
		merged.get("server_uuid", ""),
		merged.get("server_index", -1),
		merged.get("history_epoch", ""),
		MessageTime.get_now_ms(),
		message_id,
	])
	if not updated.ok:
		return updated
	return _success({"state": merged.get("state", "pending")})


func delete_local(message_id: String) -> Dictionary:
	if message_id.is_empty():
		return _failure("INVALID_INPUT")
	return _access.execute(Schema.DELETE_LOCAL, [message_id])


## 服务器行必需字段的纯校验；写入前由历史页存储调用。
func validate_server_rows(rows: Array) -> Dictionary:
	for row in rows:
		if not row is Dictionary:
			return _failure("HISTORY_INVALID")
		if not row.get("uuid") is String or str(row.get("uuid", "")).is_empty():
			return _failure("HISTORY_INVALID")
		var role := str(row.get("source", ""))
		var kind := str(row.get("type", ""))
		if not role in ROLES or not kind in KINDS:
			return _failure("HISTORY_INVALID")
		if not kind in ["image", "audio", "call", "voice_call"] and not row.get("content") is String:
			return _failure("HISTORY_INVALID")
	return _success()


## 服务器行 -> 本地对账条目；非法行返回空字典。
func build_server_entry(row: Dictionary, server_index: int) -> Dictionary:
	var uuid := str(row.get("uuid", ""))
	if uuid.is_empty():
		return {}
	var role := str(row.get("source", ""))
	var kind := str(row.get("type", ""))
	if not role in ROLES or not kind in KINDS:
		return {}
	return {
		"id": uuid,
		"server_index": server_index,
		"role": role,
		"kind": kind,
		"content": "" if kind == "image" else str(row.get("content", "")),
		"sent_ts_ms": MessageTime.convert_to_display_ms(row.get("timestamp")),
		"server_uuid": uuid,
		"client_request_id": str(row.client_request_id) if row.get("client_request_id") != null else "",
	}


## 服务器确认后清除本地副本：先按请求 id / server_uuid 精确匹配。
func remove_confirmed_local(entries: Array) -> Dictionary:
	var removed: Array = []
	for entry in entries:
		var request_id := str(entry.get("client_request_id", ""))
		if request_id.is_empty():
			request_id = str(entry.get("id", ""))
		var exact: Dictionary = _access.query(Schema.READ_LOCAL_BY_REQUEST, [
			request_id,
			str(entry.get("server_uuid", "")),
		])
		if not exact.ok:
			return exact
		var matched: Dictionary = _access.get_first_row(exact)
		if matched.is_empty():
			continue
		var local_id := str(matched.get("id", request_id))
		if removed.has(local_id):
			continue
		var deleted: Dictionary = _access.execute(Schema.DELETE_LOCAL, [local_id])
		if not deleted.ok:
			return deleted
		removed.append(local_id)
	return _success({"ids": removed})


func _insert_local(message_id: String, row: Dictionary) -> Dictionary:
	var seq_result: Dictionary = _access.query(Schema.READ_MAX_LOCAL_SEQ)
	if not seq_result.ok:
		return seq_result
	var tail: Variant = _access.get_first_row(seq_result).get("tail")
	var next_seq := (0 if tail == null else int(tail)) + 1
	var inserted: Dictionary = _access.execute(Schema.INSERT_LOCAL, [
		message_id,
		next_seq,
		str(row.get("role", "user")),
		str(row.get("kind", "text")),
		str(row.get("content", "")),
		int(row.get("sent_ts_ms", 0)),
		str(row.get("state", "pending")),
		str(row.get("error_code", "")),
		1 if bool(row.get("stream_complete", false)) else 0,
		str(row.get("payload_json", "")),
		0,
		str(row.get("server_uuid", "")),
		int(row.get("server_index", -1)),
		str(row.get("history_epoch", "")),
		MessageTime.get_now_ms(),
		MessageTime.get_now_ms(),
	])
	if not inserted.ok:
		return inserted
	return _success({"local_seq": next_seq, "created": true})


func _update_local_row(message_id: String, row: Dictionary, local_seq: int) -> Dictionary:
	var updated: Dictionary = _access.execute(Schema.UPDATE_LOCAL_FULL, [
		str(row.get("role", "user")),
		str(row.get("kind", "text")),
		str(row.get("content", "")),
		int(row.get("sent_ts_ms", 0)),
		str(row.get("state", "pending")),
		str(row.get("error_code", "")),
		1 if bool(row.get("stream_complete", false)) else 0,
		str(row.get("payload_json", "")),
		int(row.get("attempts", 0)),
		str(row.get("server_uuid", "")),
		int(row.get("server_index", -1)),
		str(row.get("history_epoch", "")),
		MessageTime.get_now_ms(),
		message_id,
	])
	if not updated.ok:
		return updated
	return _success({"local_seq": local_seq, "created": false})


func _local_row(message: Dictionary, existing: Dictionary, payload_json: String) -> Dictionary:
	var kind := _kind_of(message)
	return {
		"role": _role_of(message),
		"kind": kind,
		"content": "" if kind == "image" else str(message.get("text", message.get("content", ""))),
		"sent_ts_ms": MessageTime.convert_to_display_ms(message.get("timestamp")),
		"state": str(message.get("status", existing.get("state", "pending"))),
		"error_code": str(message.get("code", existing.get("error_code", ""))),
		"stream_complete": bool(
			message.get("stream_complete", int(existing.get("stream_complete", 1)) == 1)
		),
		"payload_json": payload_json,
		"attempts": int(existing.get("attempts", 0)),
		"server_uuid": str(message.get("server_uuid", existing.get("server_uuid", ""))),
		"server_index": int(message.get("server_index", existing.get("server_index", -1))),
		"history_epoch": str(message.get("history_epoch", existing.get("history_epoch", ""))),
	}


func _valid_local(message: Dictionary) -> Dictionary:
	if not message.get("id") is String or str(message.get("id", "")).is_empty():
		return _failure("INVALID_INPUT")
	if not _role_of(message) in ROLES or not _kind_of(message) in KINDS:
		return _failure("INVALID_INPUT")
	return (
		_success()
		if str(message.get("status", "pending")) in STATES
		else _failure("INVALID_INPUT")
	)


## 服务器侧角色名是 agent；会话层用的是 assistant。
static func _role_of(message: Dictionary) -> String:
	var role := str(message.get("role", "user"))
	return "agent" if role == "assistant" else role


static func _kind_of(message: Dictionary) -> String:
	return str(message.get("type", "text"))


static func _failure(code: String) -> Dictionary:
	return {"ok": false, "code": code, "data": {}}


static func _success(data: Dictionary = {}) -> Dictionary:
	return {"ok": true, "code": "OK", "data": data}
