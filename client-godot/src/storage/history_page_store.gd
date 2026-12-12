extends RefCounted
## 服务器历史页存储：epoch 校验、逐行 upsert、覆盖区间推进与本地副本清除。
## 依赖本地尾巴存储完成对账，但不再反向调用页存储，运行期无环。

const Schema = preload("res://src/storage/local_database_schema.gd")
const CoverageStore = preload("res://src/storage/history_coverage_store.gd")
const Validator = preload("res://src/storage/history_page_validator.gd")
const MessageTime = preload("res://src/domain/message_time.gd")
const SqliteStatementExecutor = preload("res://src/storage/sqlite_statement_executor.gd")
const LocalMessageStore = preload("res://src/storage/local_message_store.gd")

var _access: SqliteStatementExecutor
var _local_store: LocalMessageStore
var _coverage: CoverageStore


func _init(access: SqliteStatementExecutor, local_store: LocalMessageStore) -> void:
	_access = access
	_local_store = local_store
	_coverage = CoverageStore.new(access)


func save(page: Dictionary, context: Dictionary) -> Dictionary:
	var page_size := int(context.get("page_size", 0))
	if page_size <= 0:
		return _failure("HISTORY_INVALID")
	var result: Dictionary = _access.query(Schema.READ_SYNC_STATE)
	if not result.ok:
		return result
	var state: Dictionary = _access.get_first_row(result)
	var epoch := str(state.get("history_epoch", ""))
	if str(page.get("history_epoch", "")) != epoch:
		return _failure("HISTORY_EPOCH_MISMATCH")
	var bounds: Dictionary = page.get("covered_range", {})
	var through := int(
		context.get("through_index", bounds.get("through_index", -1))
	)
	if not Validator.is_valid_page(page, epoch, through, page_size, int(context.get("after_index", 0))):
		return _failure("HISTORY_INVALID")
	var rows: Array = page.get("items", [])
	var valid: Dictionary = _local_store.validate_server_rows(rows)
	if not valid.ok:
		return valid
	var entries: Array = []
	for row in rows:
		var written := _write(row, state)
		if not written.ok:
			return written
		entries.append(_local_store.build_server_entry(row, int(row.get("index", -1))))
	var covered: Dictionary = _coverage.cover(
		int(bounds.get("after_index", -1)),
		int(bounds.get("through_index", -1))
	)
	if not covered.ok:
		return covered
	var removed: Dictionary = _local_store.remove_confirmed_local(entries)
	if not removed.ok:
		return removed
	return _progress(page, state, context, removed.get("data", {}).get("ids", []))


## 实时增量只写一个正式条目；覆盖区间必须同步推进，否则下次分页会把它当缺口。
func apply_committed(item: Dictionary, expected_epoch: String = "") -> Dictionary:
	var result: Dictionary = _access.query(Schema.READ_SYNC_STATE)
	if not result.ok:
		return result
	var state: Dictionary = _access.get_first_row(result)
	var epoch := str(item.get("history_epoch", expected_epoch))
	if epoch.is_empty() or str(state.get("history_epoch", "")) != epoch:
		return _failure("HISTORY_EPOCH_MISMATCH")
	var valid: Dictionary = _local_store.validate_server_rows([item])
	if not valid.ok:
		return valid
	if not Validator.is_valid_index(item.get("index")):
		return _failure("HISTORY_INVALID")
	if not Validator.is_valid_media(item.get("media", [])):
		return _failure("HISTORY_INVALID")
	var index := int(item.get("index", -1))
	var written: Dictionary = _write(item, state)
	if not written.ok:
		return written
	var covered: Dictionary = _coverage.cover(index - 1, index)
	if not covered.ok:
		return covered
	var latest: Dictionary = _access.execute(Schema.UPDATE_LATEST_INDEX, [index])
	if not latest.ok:
		return latest
	var removed: Dictionary = _local_store.remove_confirmed_local([
		{
			"id": str(item.get("uuid", "")),
			"client_request_id": str(item.get("client_request_id", "")),
		},
	])
	if not removed.ok:
		return removed
	return _success({"removed": removed.get("data", {}).get("ids", [])})


func _progress(
		page: Dictionary,
		state: Dictionary,
		context: Dictionary,
		removed: Array) -> Dictionary:
	var bounds: Dictionary = page.get("covered_range", {})
	var baseline := int(state.get("baseline_index", -1))
	if str(context.get("direction", "")) == "initial":
		baseline = int(context.get("through_index", bounds.get("through_index", -1)))
	var next_end := int(bounds.get("after_index", -1))
	if str(context.get("direction", "")) == "latest":
		baseline = int(bounds.through_index)
		next_end = int(state.get("next_end", -1))
	var updated: Dictionary = _access.execute(Schema.UPDATE_PROGRESS, [next_end, baseline])
	if not updated.ok:
		return updated
	return _success({
		"removed": removed,
		"next_end": next_end,
		"baseline_index": baseline,
		"revision": int(state.get("revision", 0)) + 1,
	})


func _write(row: Dictionary, state: Dictionary) -> Dictionary:
	var uuid := str(row.get("uuid", ""))
	var index := int(row.get("index", -1))
	var conflict: Dictionary = _access.query(
		Schema.READ_SERVER_CONFLICT, [uuid, index]
	)
	if not conflict.ok:
		return conflict
	for existing in _access.get_rows(conflict):
		if str(existing.get("id", "")) != uuid or int(existing.get("server_index", -1)) != index:
			return _failure("HISTORY_IDENTITY_CONFLICT")
	var request_id_raw: Variant = row.get("client_request_id")
	var request_id := "" if request_id_raw == null else str(request_id_raw)
	var inserted: Dictionary = _access.execute(Schema.INSERT_SERVER_V2, [
		uuid,
		index,
		str(row.get("source", "")),
		str(row.get("type", "")),
		"" if str(row.get("type", "")) == "image" else str(row.get("content", "")),
		MessageTime.convert_to_display_ms(row.get("timestamp")),
		MessageTime.get_now_ms(),
		str(state.get("user_id", "")),
		str(state.get("character_id", "")),
		str(state.get("history_epoch", "")),
		request_id,
		JSON.stringify(row.get("media", [])),
		JSON.stringify(row),
	])
	if not inserted.ok:
		return inserted
	return _media(uuid, row.get("media", []))


func _media(message_id: String, media: Array) -> Dictionary:
	var cleared: Dictionary = _access.execute(Schema.DELETE_MEDIA, [message_id])
	if not cleared.ok:
		return cleared
	for medium in media:
		if not medium is Dictionary:
			return _failure("HISTORY_INVALID")
		var available := bool(medium.get("available", false))
		var result: Dictionary = _access.execute(Schema.INSERT_MEDIA, [
			message_id,
			str(medium.get("purpose", "")),
			str(medium.get("status", "available" if available else "unavailable")),
			1 if available else 0,
			str(medium.get("mime_type", "")),
			int(medium.get("byte_length", 0)),
			int(medium.get("duration_ms", 0)),
			JSON.stringify(medium),
		])
		if not result.ok:
			return result
	return _success()


static func _failure(code: String) -> Dictionary:
	return {"ok": false, "code": code, "data": {}}


static func _success(data: Dictionary = {}) -> Dictionary:
	return {"ok": true, "code": "OK", "data": data}
