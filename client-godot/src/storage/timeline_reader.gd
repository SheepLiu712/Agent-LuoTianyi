extends RefCounted
## 聊天读路径：服务器历史按 server_index 升序，本地尾部按 local_seq 升序。
## 两个资源分开查询再拼接，不做全表排序、不做重编号。

const Schema = preload("res://src/storage/local_database_schema.gd")
const SqliteStatementExecutor = preload("res://src/storage/sqlite_statement_executor.gd")

const DEFAULT_LIMIT := Schema.DEFAULT_PAGE_LIMIT
const MAX_LIMIT := 100

var _access: SqliteStatementExecutor


func _init(access: SqliteStatementExecutor) -> void:
	_access = access


## 最新窗口：服务端最近一页（升序返回）+ 全部本地尾部。
func latest(limit: int = DEFAULT_LIMIT) -> Dictionary:
	if not _is_valid_limit(limit):
		return _failure("INVALID_INPUT")
	var state: Dictionary = _access.query(Schema.READ_SYNC_STATE)
	if not state.ok:
		return state
	var meta: Dictionary = _access.get_first_row(state)
	var server: Dictionary = _covered_rows(int(meta.get("latest_index", -1)), limit)
	if not server.ok:
		return server
	var local: Dictionary = _access.query(Schema.READ_ALL_LOCAL)
	if not local.ok:
		return local
	var rows: Array = _access.get_rows(server)
	rows.reverse()
	rows.append_array(_access.get_rows(local))
	return _page(rows, server.get("data", {}).get("gap", {}))


## 上翻一页：锚点可能位于服务器历史或本地尾部。
func before(anchor_id: String, limit: int = DEFAULT_LIMIT) -> Dictionary:
	if not _is_valid_limit(limit) or anchor_id.is_empty():
		return _failure("INVALID_INPUT")
	var local: Dictionary = _access.query(Schema.READ_LOCAL_BY_ID, [anchor_id])
	if not local.ok:
		return local
	var local_row: Dictionary = _access.get_first_row(local)
	if not local_row.is_empty():
		return _before_local(int(local_row.get("local_seq", 0)), limit)
	var server: Dictionary = _access.query(Schema.READ_SERVER_BY_ID, [anchor_id])
	if not server.ok:
		return server
	var server_row: Dictionary = _access.get_first_row(server)
	if server_row.is_empty():
		return _failure("ANCHOR_MISSING")
	return _before_server(int(server_row.get("server_index", -1)), limit)


## 本地尾部之前的记录：先取更早的本地行，不足一页再用服务器历史补足。
func _before_local(local_seq: int, limit: int) -> Dictionary:
	var older: Dictionary = _access.query(Schema.READ_LOCAL_BEFORE, [local_seq, limit])
	if not older.ok:
		return older
	var rows: Array = _access.get_rows(older)
	rows.reverse()
	var missing := limit - rows.size()
	if missing <= 0:
		return _page(rows)
	var state: Dictionary = _access.query(Schema.READ_SYNC_STATE)
	if not state.ok:
		return state
	var meta: Dictionary = _access.get_first_row(state)
	var server: Dictionary = _covered_rows(int(meta.get("latest_index", -1)), missing)
	if not server.ok:
		return server
	var server_rows: Array = _access.get_rows(server)
	server_rows.reverse()
	server_rows.append_array(rows)
	return _page(server_rows, server.get("data", {}).get("gap", {}))


func _before_server(server_index: int, limit: int) -> Dictionary:
	var result: Dictionary = _covered_rows(server_index - 1, limit)
	if not result.ok:
		return result
	var rows: Array = _access.get_rows(result)
	rows.reverse()
	return _page(rows, result.get("data", {}).get("gap", {}))


func _covered_rows(through: int, limit: int) -> Dictionary:
	if through <= 0:
		return _success({"rows": []})
	var coverage: Dictionary = _access.query(Schema.READ_COVERAGE_AT, [through, through])
	if not coverage.ok:
		return coverage
	var interval: Dictionary = _access.get_first_row(coverage)
	if interval.is_empty():
		return _success({
			"rows": [],
			"gap": {"after_index": 0, "through_index": through},
		})
	var lo := int(interval.get("lo", 0))
	var result: Dictionary = _access.query(Schema.READ_SERVER_IN_RANGE, [lo, through, limit])
	if not result.ok:
		return result
	var rows: Array = _access.get_rows(result)
	var gap := {}
	if rows.size() < limit and lo > 0:
		gap = {"after_index": 0, "through_index": lo}
	return _success({"rows": rows, "gap": gap})


func _page(rows: Array, gap: Dictionary = {}) -> Dictionary:
	var revision: Dictionary = _access.query(Schema.READ_REVISION)
	if not revision.ok:
		return revision
	return _success({
		"messages": rows,
		"revision": int(_access.get_first_row(revision).get("revision", 0)),
		"gap": gap,
	})


static func _is_valid_limit(limit: int) -> bool:
	return limit >= 1 and limit <= MAX_LIMIT


static func _failure(code: String) -> Dictionary:
	return {"ok": false, "code": code, "data": {}}


static func _success(data: Dictionary) -> Dictionary:
	return {"ok": true, "code": "OK", "data": data}
