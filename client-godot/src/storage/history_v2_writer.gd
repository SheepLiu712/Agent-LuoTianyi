extends RefCounted
const Schema = preload("res://src/storage/history_schema.gd")
const Coverage = preload("res://src/storage/history_coverage.gd")
const Contract = preload("res://src/storage/history_page_contract.gd")
const MessageTime = preload("res://src/domain/message_time.gd")
var _access: RefCounted


func _init(access: RefCounted) -> void:
	_access = access


func save(page: Dictionary, context: Dictionary, writer: RefCounted) -> Dictionary:
	var result: Dictionary = _access.query(Schema.READ_SYNC_STATE)
	if not result.ok:
		return result
	var state: Dictionary = _access.first_row(result)
	if str(page.get("history_epoch", "")) != str(state.history_epoch):
		return _failure("HISTORY_EPOCH_MISMATCH")
	var through := int(context.get("through_index", page.get("covered_range", {}).get("through_index", -1)))
	if not Contract.valid_page(page, str(state.history_epoch), through, maxi(page.get("items", []).size(), 1)):
		return _failure("HISTORY_INVALID")
	var valid: Dictionary = writer._valid_rows(page.items)
	if not valid.ok:
		return valid
	var entries: Array = []
	for row in page.items:
		var written := _write(row, state)
		if not written.ok:
			return written
		entries.append(writer._server_entry(row, int(row.index)))
	var covered: Dictionary = Coverage.new(_access).cover(int(page.covered_range.after_index), int(page.covered_range.through_index))
	if not covered.ok:
		return covered
	var removed: Dictionary = writer._remove_confirmed(entries, true)
	if not removed.ok:
		return removed
	return _progress(page, state, context, removed.data.ids)


## 实时增量事件只写入一个正式条目；覆盖区间必须同步推进，否则下次分页会把它当缺口。
func apply_committed(item: Dictionary, expected_epoch: String = "") -> Dictionary:
	var result: Dictionary = _access.query(Schema.READ_SYNC_STATE)
	if not result.ok:
		return result
	var state: Dictionary = _access.first_row(result)
	var epoch := str(item.get("history_epoch", expected_epoch))
	if epoch.is_empty() or str(state.history_epoch) != epoch:
		return _failure("HISTORY_EPOCH_MISMATCH")
	var written: Dictionary = _write(item, state)
	if not written.ok:
		return written
	var covered: Dictionary = Coverage.new(_access).cover(int(item.index) - 1, int(item.index))
	if not covered.ok:
		return covered
	var latest: Dictionary = _access.execute(Schema.UPDATE_LATEST_INDEX, [int(item.index)])
	if not latest.ok:
		return latest
	var removed: Dictionary = preload("res://src/storage/history_page_writer.gd").new(_access)._remove_confirmed([
		{"id":str(item.uuid), "client_request_id":str(item.get("client_request_id", ""))}
	], true)
	if not removed.ok:
		return removed
	return {"ok": true, "code": "OK", "data": {"removed": removed.data.ids}}


func _progress(page: Dictionary, state: Dictionary, context: Dictionary, removed: Array) -> Dictionary:
	var baseline := int(state.baseline_index)
	if str(context.get("direction", "")) == "initial":
		baseline = int(context.get("through_index", page.covered_range.through_index))
	var next_end := int(page.covered_range.after_index)
	var updated: Dictionary = _access.execute(Schema.UPDATE_PROGRESS, [next_end, baseline])
	if not updated.ok:
		return updated
	return {"ok": true, "code": "OK", "data": {"removed": removed,
		"next_end": next_end, "baseline_index": baseline, "revision": int(state.revision) + 1}}


func _write(row: Dictionary, state: Dictionary) -> Dictionary:
	var conflict: Dictionary = _access.query("SELECT id,server_index FROM messages WHERE id=? OR server_index=?", [row.uuid, int(row.index)])
	if not conflict.ok:
		return conflict
	for existing in _access.rows_of(conflict):
		if str(existing.id) != str(row.uuid) or int(existing.server_index) != int(row.index):
			return _failure("HISTORY_IDENTITY_CONFLICT")
	var inserted: Dictionary = _access.execute(Schema.INSERT_SERVER_V2, [
		row.uuid, int(row.index), row.source, row.type,
		"" if str(row.type) == "image" else str(row.get("content", "")),
		MessageTime.convert_to_display_ms(row.get("timestamp")), MessageTime.get_now_ms(),
		state.user_id, state.character_id, state.history_epoch, str(row.get("client_request_id", "") if row.get("client_request_id") != null else ""),
		JSON.stringify(row.get("media", [])), JSON.stringify(row)])
	if not inserted.ok:
		return inserted
	return _media(str(row.uuid), row.get("media", []))


func _media(message_id: String, media: Array) -> Dictionary:
	var cleared: Dictionary = _access.execute("DELETE FROM message_media WHERE message_id=?", [message_id])
	if not cleared.ok:
		return cleared
	for medium in media:
		var available := bool(medium.get("available", false))
		var result: Dictionary = _access.execute("INSERT INTO message_media VALUES(?,?,?,?,?,?,?,?)", [message_id,
			medium.purpose, str(medium.get("status", "available" if available else "unavailable")), 1 if available else 0,
			str(medium.get("mime_type", "")), int(medium.get("byte_length", 0)), int(medium.get("duration_ms", 0)), JSON.stringify(medium)])
		if not result.ok:
			return result
	return {"ok": true, "code": "OK", "data": {}}


static func _failure(code: String) -> Dictionary:
	return {"ok": false, "code": code, "data": {}}
