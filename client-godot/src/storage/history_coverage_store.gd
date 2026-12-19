extends RefCounted
## 覆盖区间采用服务端的 (lo, hi]，空结果也能证明区间已查询。
## 同时持久化 sync_state 的身份、epoch 与最新序号。

const Schema = preload("res://src/storage/local_database_schema.gd")
const JsonNumber = preload("res://src/domain/json_number.gd")
const SqliteStatementExecutor = preload("res://src/storage/sqlite_statement_executor.gd")

var _access: SqliteStatementExecutor


func _init(access: SqliteStatementExecutor) -> void:
	_access = access


func apply_state(state: Dictionary) -> Dictionary:
	if not _is_valid_state(state):
		return _failure("HISTORY_INVALID")
	var previous: Dictionary = _access.query(Schema.READ_SYNC_STATE)
	if not previous.ok:
		return previous
	var old: Dictionary = _access.get_first_row(previous)
	var has_epoch_changed := str(old.get("history_epoch", "")) != str(state.get("history_epoch", ""))
	var has_identity_changed := not str(old.get("user_id", "")).is_empty() and (
		str(old.get("user_id", "")) != str(state.get("user_id", ""))
		or str(old.get("character_id", "")) != str(state.get("character_id", ""))
	)
	if has_identity_changed:
		return _failure("HISTORY_IDENTITY_MISMATCH")
	if has_epoch_changed:
		var cleared: Dictionary = _access.execute_block(Schema.CLEAR_SERVER_HISTORY)
		if not cleared.ok:
			return cleared
	var latest := (
		int(state.get("latest_index", 0))
		if has_epoch_changed
		else maxi(int(state.get("latest_index", 0)), int(old.get("latest_index", 0)))
	)
	var saved: Dictionary = _access.execute(Schema.WRITE_SYNC_IDENTITY, [
		str(state.get("user_id", "")),
		str(state.get("character_id", "")),
		str(state.get("history_epoch", "")),
		latest,
	])
	if not saved.ok:
		return saved
	return _success({"epoch_changed": has_epoch_changed, "latest_index": latest})


func cover(lo: int, hi: int) -> Dictionary:
	var overlap: Dictionary = _access.query(Schema.READ_COVERAGE_OVERLAP, [lo, hi])
	if not overlap.ok:
		return overlap
	var bounds: Dictionary = _access.get_first_row(overlap)
	if bounds.get("lo") != null:
		lo = mini(lo, int(bounds.get("lo", lo)))
		hi = maxi(hi, int(bounds.get("hi", hi)))
	var removed: Dictionary = _access.execute(Schema.DELETE_COVERAGE_OVERLAP, [lo, hi])
	if not removed.ok:
		return removed
	return _access.execute(Schema.INSERT_COVERAGE, [lo, hi])


func read_metadata() -> Dictionary:
	var state: Dictionary = _access.query(Schema.READ_SYNC_STATE)
	if not state.ok:
		return state
	var coverage: Dictionary = _access.query(Schema.READ_COVERAGE)
	if not coverage.ok:
		return coverage
	var data: Dictionary = _access.get_first_row(state).duplicate()
	data["scope"] = str(data.get("scope_key", ""))
	data["coverage"] = _access.get_rows(coverage)
	data["gaps"] = compute_gaps(
		data["coverage"], 0, int(data.get("latest_index", 0))
	)
	return _success(data)


static func compute_gaps(coverage: Array, lo: int, hi: int) -> Array:
	var missing: Array = []
	var cursor := lo
	for interval in coverage:
		var left := clampi(int(interval.get("lo", lo)), lo, hi)
		var right := clampi(int(interval.get("hi", hi)), lo, hi)
		if left > cursor:
			missing.append({"after_index": cursor, "through_index": left})
		cursor = maxi(cursor, right)
	if cursor < hi:
		missing.append({"after_index": cursor, "through_index": hi})
	return missing


static func _is_valid_state(state: Dictionary) -> bool:
	for key in ["user_id", "character_id", "history_epoch"]:
		if not state.get(key) is String or str(state.get(key, "")).strip_edges().is_empty():
			return false
	return JsonNumber.parse_index(state.get("latest_index")) >= 0


static func _failure(code: String) -> Dictionary:
	return {"ok": false, "code": code, "data": {}}


static func _success(data: Dictionary = {}) -> Dictionary:
	return {"ok": true, "code": "OK", "data": data}
