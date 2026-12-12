extends RefCounted
## Single source of truth for the visible timeline.
##
## Identity is the server message uuid. Index is ordering only: pages may
## overlap, be replayed, or arrive after a live notice, and none of that may
## duplicate or reorder a message. Pending local echoes are reconciled through
## `client_request_id`. Any account, character or history epoch change clears
## the whole timeline.

const MAX_ROWS := 2000

var _rows: Array[Dictionary] = []
var _seen: Dictionary = {}
var _account_key := ""
var _character_id := ""
var _epoch := ""
var _latest_index := 0


func reset(account_key: String, character_id: String, epoch: String = "") -> void:
	_rows.clear()
	_seen.clear()
	_account_key = account_key
	_character_id = character_id
	_epoch = epoch
	_latest_index = 0


func apply_state(state: Dictionary) -> Dictionary:
	var state_character := str(state.get("character_id", ""))
	if (
		not state_character.is_empty()
		and not _character_id.is_empty()
		and state_character != _character_id
	):
		return _result("ISOLATION_MISMATCH")
	var epoch := str(state.get("history_epoch", ""))
	if epoch.is_empty():
		return _result("INVALID_STATE")
	var cleared := false
	if not _epoch.is_empty() and epoch != _epoch:
		_reset_rows()
		cleared = true
	_epoch = epoch
	var latest := int(state.get("latest_index", 0))
	if latest < 0:
		return _result("INVALID_STATE")
	_latest_index = maxi(_latest_index, latest)
	return _result("", cleared, 0)


func merge_page(page: Dictionary) -> Dictionary:
	var page_epoch := str(page.get("history_epoch", ""))
	if _epoch.is_empty() or page_epoch != _epoch:
		return _result("HISTORY_EPOCH_MISMATCH")
	var raw_items: Variant = page.get("items")
	if not raw_items is Array:
		return _result("INVALID_PAGE")
	var inserted := 0
	var updated := 0
	var reconciled := 0
	for raw_item in raw_items:
		if not raw_item is Dictionary:
			continue
		var outcome := _upsert(raw_item, false)
		if outcome == "inserted":
			inserted += 1
		elif outcome == "updated":
			updated += 1
		elif outcome == "reconciled":
			reconciled += 1
	_latest_index = maxi(_latest_index, int(page.get("snapshot_latest_index", 0)))
	_sort_rows()
	return _result("", false, inserted, updated, reconciled)


## `message.committed` / history notice. Live values win over stored history.
func apply_notice(payload: Dictionary) -> Dictionary:
	var event_type := str(payload.get("event_type", "message.committed"))
	if event_type == "history.changed":
		return _apply_history_changed(payload)
	var epoch := str(payload.get("history_epoch", ""))
	if not epoch.is_empty() and not _epoch.is_empty() and epoch != _epoch:
		return _result("HISTORY_EPOCH_MISMATCH")
	var item: Variant = payload.get("item")
	if not item is Dictionary:
		return _result("INVALID_NOTICE")
	var outcome := _upsert(item, true)
	_sort_rows()
	if outcome == "inserted":
		return _result("", false, 1)
	var updated := 1 if outcome == "updated" else 0
	var reconciled := 1 if outcome == "reconciled" else 0
	return _result("", false, 0, updated, reconciled)


func _apply_history_changed(payload: Dictionary) -> Dictionary:
	var latest := int(payload.get("latest_index", _latest_index))
	if latest <= _latest_index:
		return _result("")
	_latest_index = latest
	return _result("", false, 0)


func add_local_pending(client_msg_id: String, text: String) -> Dictionary:
	if client_msg_id.is_empty():
		return _result("INVALID_INPUT")
	var uuid := "local:" + client_msg_id
	if _seen.has(uuid):
		return _result("")
	var row := {
		"uuid": uuid,
		"index": 0,
		"type": "text",
		"source": "user",
		"content": text,
		"timestamp": int(Time.get_unix_time_from_system() * 1000.0),
		"client_request_id": client_msg_id,
		"pending": true,
		"failed": false,
		"uncertain": false,
		"meta": "发送中…",
	}
	_rows.append(row)
	_seen[uuid] = true
	_trim()
	return _result("", false, 1)


## Older servers omit `ok` on a successful ACK; only an explicit false fails.
static func ack_ok(payload: Dictionary) -> bool:
	return not payload.has("ok") or bool(payload["ok"])


func apply_ack(client_msg_id: String, payload: Dictionary) -> Dictionary:
	var row := _find_by_request_id(client_msg_id)
	if row.is_empty():
		return _result("")
	if not ack_ok(payload):
		row["pending"] = false
		row["failed"] = true
		row["uncertain"] = false
		row["meta"] = str(payload.get("message", payload.get("code", "发送失败")))
		return _result("", false, 0, 1)
	var message_uuid := _text(payload.get("message_uuid", ""))
	if message_uuid.is_empty():
		return _result("")
	_seen.erase(_text(row.get("uuid", "")))
	row["uuid"] = message_uuid
	row["index"] = int(payload.get("index", row.get("index", 0)))
	row["pending"] = false
	row["failed"] = false
	row["uncertain"] = false
	row["meta"] = ""
	if not _seen.has(message_uuid):
		_seen[message_uuid] = true
	_sort_rows()
	return _result("", false, 0, 1)


func mark_send_failed(client_msg_id: String, detail: String) -> Dictionary:
	var row := _find_by_request_id(client_msg_id)
	if row.is_empty():
		return _result("")
	row["pending"] = false
	row["failed"] = true
	row["uncertain"] = false
	row["meta"] = detail
	return _result("", false, 0, 1)


## A missing ACK after reconnect is not proof that the server rejected the
## message; keep the row visibly uncertain until history reconciles it.
func mark_send_uncertain(client_msg_id: String, detail: String) -> Dictionary:
	var row := _find_by_request_id(client_msg_id)
	if row.is_empty():
		return _result("")
	row["pending"] = false
	row["failed"] = false
	row["uncertain"] = true
	row["meta"] = detail
	return _result("", false, 0, 1)


func _upsert(item: Dictionary, live: bool) -> String:
	var uuid := _text(item.get("uuid", ""))
	var index := int(item.get("index", 0))
	if uuid.is_empty() or index < 1:
		return "ignored"
	var request_id := _text(item.get("client_request_id", ""))
	if not request_id.is_empty():
		var pending := _find_by_request_id(request_id)
		if not pending.is_empty() and _text(pending.get("uuid", "")) != uuid:
			_seen.erase(_text(pending.get("uuid", "")))
			pending["uuid"] = uuid
			pending["index"] = index
			pending["pending"] = false
			pending["failed"] = false
			pending["uncertain"] = false
			pending["meta"] = ""
			_seen[uuid] = true
			_merge_fields(pending, item, true)
			return "reconciled"
	if _seen.has(uuid):
		var existing := _find_by_uuid(uuid)
		if existing.is_empty():
			return "ignored"
		if _merge_fields(existing, item, live):
			return "updated"
		return "ignored"
	_rows.append(_make_row(item))
	_seen[uuid] = true
	_trim()
	return "inserted"


func _merge_fields(target: Dictionary, item: Dictionary, live: bool) -> bool:
	var changed := false
	var content := _text(item.get("content", ""))
	var type := _text(item.get("type", ""))
	if type.is_empty():
		type = _text(target.get("type", "text"))
	var timestamp := _normalize_timestamp(item.get("timestamp", 0))
	if live:
		if not content.is_empty() and content != _text(target.get("content", "")):
			target["content"] = content
			changed = true
		if not type.is_empty():
			target["type"] = type
		if timestamp > 0 and timestamp >= int(target.get("timestamp", 0)):
			target["timestamp"] = timestamp
			changed = true
	elif int(target.get("timestamp", 0)) == 0:
		if timestamp > 0:
			target["timestamp"] = timestamp
			changed = true
	if _text(target.get("content", "")).is_empty() and not content.is_empty():
		target["content"] = content
		changed = true
	if _text(target.get("client_request_id", "")).is_empty():
		var request_id := _text(item.get("client_request_id", ""))
		if not request_id.is_empty():
			target["client_request_id"] = request_id
			changed = true
	if _text(target.get("source", "")) == "":
		var source := _text(item.get("source", "character"))
		target["source"] = source if not source.is_empty() else "character"
	return changed


func _make_row(item: Dictionary) -> Dictionary:
	var type := _text(item.get("type", ""))
	if type.is_empty():
		type = "text"
	var content := _text(item.get("content", ""))
	if content.is_empty():
		content = _placeholder_for(type)
	return {
		"uuid": _text(item.get("uuid", "")),
		"index": int(item.get("index", 0)),
		"type": type,
		"source": _source_or_default(item),
		"content": content,
		"timestamp": _normalize_timestamp(item.get("timestamp", 0)),
		"client_request_id": _text(item.get("client_request_id", "")),
		"pending": false,
		"failed": false,
		"meta": "",
	}


static func _placeholder_for(type: String) -> String:
	match type:
		"image":
			return "[图片消息]"
		"audio":
			return "[语音消息]"
		"call":
			return "[通话记录]"
	return ""


func _sort_rows() -> void:
	_rows.sort_custom(func(left: Dictionary, right: Dictionary) -> bool:
		var left_index := int(left.get("index", 0))
		var right_index := int(right.get("index", 0))
		var left_pending := left_index <= 0
		var right_pending := right_index <= 0
		if left_pending != right_pending:
			return not left_pending
		if left_index != right_index:
			return left_index < right_index
		return str(left.get("uuid", "")) < str(right.get("uuid", ""))
	)


func _trim() -> void:
	while _rows.size() > MAX_ROWS:
		var removed: Dictionary = _rows.pop_front()
		_seen.erase(_text(removed.get("uuid", "")))


func _find_by_uuid(uuid: String) -> Dictionary:
	for row in _rows:
		if _text(row.get("uuid", "")) == uuid:
			return row
	return {}


func _find_by_request_id(client_msg_id: String) -> Dictionary:
	if client_msg_id.is_empty():
		return {}
	for row in _rows:
		if _text(row.get("client_request_id", "")) == client_msg_id:
			return row
	return {}


static func _text(value: Variant) -> String:
	return value if value is String else ""


static func _source_or_default(item: Dictionary) -> String:
	var source := _text(item.get("source", ""))
	return source if not source.is_empty() else "character"


## Server history timestamps are ISO strings; live fixtures may use Unix ms.
static func _normalize_timestamp(value: Variant) -> int:
	if value is int or value is float:
		var numeric := int(value)
		if numeric > 0 and numeric < 100000000000:
			return numeric * 1000
		return numeric
	if not (value is String):
		return 0
	var text := str(value).strip_edges()
	if text.is_valid_int():
		return _normalize_timestamp(int(text))
	text = text.replace(" ", "T").trim_suffix("Z")
	var dot := text.find(".")
	if dot >= 0:
		text = text.left(dot)
	if text.is_empty():
		return 0
	var unix := Time.get_unix_time_from_datetime_string(text)
	return int(unix * 1000) if unix > 0 else 0


func items() -> Array[Dictionary]:
	var copy: Array[Dictionary] = []
	for row in _rows:
		copy.append(row.duplicate(true))
	return copy


func is_empty() -> bool:
	return _rows.is_empty()


func epoch() -> String:
	return _epoch


func character_id() -> String:
	return _character_id


func latest_index() -> int:
	return _latest_index


func oldest_index() -> int:
	for row in _rows:
		var index := int(row.get("index", 0))
		if index > 0:
			return index
	return 0


func has_index(index: int) -> bool:
	for row in _rows:
		if int(row.get("index", 0)) == index:
			return true
	return false


func _reset_rows() -> void:
	_rows.clear()
	_seen.clear()
	_latest_index = 0


func _result(
	code: String,
	cleared: bool = false,
	inserted: int = 0,
	updated: int = 0,
	reconciled: int = 0
) -> Dictionary:
	return {
		"ok": code.is_empty(),
		"code": code,
		"cleared": cleared,
		"inserted": inserted,
		"updated": updated,
		"reconciled": reconciled,
	}
