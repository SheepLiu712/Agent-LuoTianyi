extends RefCounted
## 区间采用服务端的 (lo, hi]，空结果也能证明区间已查询。
const Schema = preload("res://src/storage/history_schema.gd")
var _access: RefCounted


func _init(access: RefCounted) -> void:
	_access = access


func apply_state(state: Dictionary) -> Dictionary:
	if not _valid_state(state):
		return _failure("HISTORY_INVALID")
	var previous: Dictionary = _access.query(Schema.READ_SYNC_STATE)
	if not previous.ok:
		return previous
	var old: Dictionary = _access.first_row(previous)
	var changed := str(old.get("history_epoch", "")) != str(state.history_epoch)
	var identity_changed := not str(old.get("user_id", "")).is_empty() and (
		str(old.user_id) != str(state.user_id) or str(old.character_id) != str(state.character_id))
	if identity_changed:
		return _failure("HISTORY_IDENTITY_MISMATCH")
	if changed:
		var cleared: Dictionary = _access.execute_block("DELETE FROM messages; DELETE FROM history_coverage; UPDATE sync_state SET next_end=-1,baseline_index=-1;")
		if not cleared.ok:
			return cleared
	var latest := int(state.latest_index) if changed else maxi(int(state.latest_index), int(old.latest_index))
	var saved: Dictionary = _access.execute("UPDATE sync_state SET user_id=?,character_id=?,history_epoch=?,latest_index=?,revision=revision+1 WHERE id=1", [
		state.user_id, state.character_id, state.history_epoch, latest])
	if not saved.ok:
		return saved
	return {"ok": true, "code": "OK", "data": {"epoch_changed": changed, "latest_index": latest}}


func cover(lo: int, hi: int) -> Dictionary:
	var overlap: Dictionary = _access.query("SELECT MIN(lo) AS lo,MAX(hi) AS hi FROM history_coverage WHERE hi>=? AND lo<=?", [lo, hi])
	if not overlap.ok:
		return overlap
	var bounds: Dictionary = _access.first_row(overlap)
	if bounds.get("lo") != null:
		lo = mini(lo, int(bounds.lo))
		hi = maxi(hi, int(bounds.hi))
	var removed: Dictionary = _access.execute("DELETE FROM history_coverage WHERE hi>=? AND lo<=?", [lo, hi])
	if not removed.ok:
		return removed
	return _access.execute("INSERT INTO history_coverage(lo,hi) VALUES(?,?)", [lo, hi])


func read() -> Dictionary:
	var state: Dictionary = _access.query(Schema.READ_SYNC_STATE)
	if not state.ok:
		return state
	var coverage: Dictionary = _access.query("SELECT lo,hi FROM history_coverage ORDER BY lo")
	if not coverage.ok:
		return coverage
	var data: Dictionary = _access.first_row(state).duplicate()
	data.scope = str(data.scope_key)
	data.coverage = _access.rows_of(coverage)
	data.gaps = gaps(data.coverage, 0, int(data.latest_index))
	return {"ok": true, "code": "OK", "data": data}


static func gaps(coverage: Array, lo: int, hi: int) -> Array:
	var missing: Array = []
	var cursor := lo
	for interval in coverage:
		var left := clampi(int(interval.lo), lo, hi)
		var right := clampi(int(interval.hi), lo, hi)
		if left > cursor:
			missing.append({"after_index": cursor, "through_index": left})
		cursor = maxi(cursor, right)
	if cursor < hi:
		missing.append({"after_index": cursor, "through_index": hi})
	return missing


static func _valid_state(state: Dictionary) -> bool:
	for key in ["user_id", "character_id", "history_epoch"]:
		if not state.get(key) is String or str(state[key]).strip_edges().is_empty():
			return false
	var latest: Variant = state.get("latest_index")
	return (latest is int or latest is float) and is_finite(float(latest)) and latest >= 0 and latest == floor(float(latest))


static func _failure(code: String) -> Dictionary:
	return {"ok": false, "code": code, "data": {}}
