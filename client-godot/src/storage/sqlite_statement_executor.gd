extends RefCounted
## SQLite 语句执行器：唯一持有 SQL 执行细节的地方。
## 只做四件事：查、执行、按块执行、事务包裹。
## 业务语义（分页、去重、重编号）一律不在这一层，
## 上层因此可以只依赖 `{ok, code, data}` 这一种返回形态。

const Schema = preload("res://src/storage/local_database_schema.gd")
const LogSchema = preload("res://src/logging/log_schema.gd")

# 原因：SQLite 是 ClassDB 动态注册的插件类型，无法在解析期声明具体脚本类型。
var _db: Object


func _init(db: Object) -> void:
	_db = db


static func make_failure(code: String, detail: String = "") -> Dictionary:
	return {"ok": false, "code": code, "detail": detail, "data": {}}


static func make_success(data: Dictionary = {}) -> Dictionary:
	return {"ok": true, "code": "OK", "data": data}


func query(sql: String, bindings: Array = []) -> Dictionary:
	if not is_ready():
		return make_failure("CACHE_CONNECTION_INVALID", "database connection is not ready")
	if not _db.query_with_bindings(sql, bindings):
		return _sql_failure(sql)
	return make_success({"rows": _db.query_result.duplicate()})


func execute(sql: String, bindings: Array = []) -> Dictionary:
	if not is_ready():
		return make_failure("CACHE_CONNECTION_INVALID", "database connection is not ready")
	if not _db.query_with_bindings(sql, bindings):
		return _sql_failure(sql)
	return make_success()


# 逐条执行多语句块；任一失败即返回，不再继续后续语句。
func execute_block(block: String) -> Dictionary:
	for sql in Schema.split_statements(block):
		var result := execute(sql)
		if not result.ok:
			return result
	return make_success()


# BEGIN IMMEDIATE：写事务一开始就拿写锁，避免提交时才暴露冲突。
func transaction(action: Callable, label: String = "") -> Dictionary:
	if not is_ready():
		return make_failure("CACHE_CONNECTION_INVALID", "database connection is not ready")
	var started := Time.get_ticks_usec()
	var transaction_id := LogSchema.new_transaction_id()
	var begun := execute("BEGIN IMMEDIATE")
	if not begun.ok:
		begun.transaction = _transaction_meta(transaction_id, label, "begin_failed", "failure", started)
		return begun
	var result: Dictionary = action.call()
	if not result.get("ok", false):
		var rolled := _rollback(result)
		rolled.transaction = _transaction_meta(transaction_id, label, "rolled_back", "failure", started)
		return rolled
	var committed := execute("COMMIT")
	if not committed.ok:
		var failed := _rollback(committed)
		failed.transaction = _transaction_meta(transaction_id, label, "commit_failed", "failure", started)
		return failed
	result.transaction = _transaction_meta(transaction_id, label, "committed", "success", started)
	return result


func is_ready() -> bool:
	return _db != null


func get_first_row(result: Dictionary) -> Dictionary:
	var rows: Array = result.get("data", {}).get("rows", [])
	return rows[0] if not rows.is_empty() else {}


func get_rows(result: Dictionary) -> Array:
	return result.get("data", {}).get("rows", [])


# 表名只来自本工程的常量，不接受外部输入。
func has_table(name: String) -> bool:
	var result := query("SELECT name FROM sqlite_master WHERE type='table' AND name=?", [name])
	return result.ok and not get_rows(result).is_empty()


func get_column_names(table: String) -> Array:
	var names: Array = []
	for row in get_rows(query(Schema.TABLE_COLUMNS % table)):
		names.append(str(row.get("name", "")))
	return names


func get_index_names(table: String) -> Array:
	var names: Array = []
	for row in get_rows(query(Schema.TABLE_INDEXES % table)):
		names.append(str(row.get("name", "")))
	return names


func get_table_names() -> Array:
	var names: Array = []
	for row in get_rows(query(Schema.SCHEMA_TABLES)):
		names.append(str(row.get("name", "")))
	return names


func get_foreign_key_violations() -> Array:
	return get_rows(query(Schema.FOREIGN_KEY_CHECK))


func _sql_failure(sql: String) -> Dictionary:
	var message: Variant = _db.get("error_message")
	var detail := str(message) if message is String and not message.is_empty() else "unknown sqlite error"
	return {
		"ok": false,
		"code": "CACHE_SQL_FAILED",
		"detail": "%s | SQL: %s" % [detail, sql.left(120)],
		"data": {},
	}


func _transaction_meta(
		transaction_id: String,
		label: String,
		phase: String,
		outcome: String,
		started: int) -> Dictionary:
	var duration_ms := int((Time.get_ticks_usec() - started) / 1000.0)
	return {
		"transaction_id": transaction_id,
		"scope": "sqlite",
		"operation": label if not label.is_empty() else "unknown",
		"phase": phase,
		"outcome": outcome,
		"duration_ms": duration_ms,
		"trace_id": transaction_id,
	}


func _rollback(failure_result: Dictionary) -> Dictionary:
	var rolled := execute("ROLLBACK")
	if not rolled.ok:
		# 回滚失败不能覆盖原始 SQL 错误：保留 code/detail，并附上回滚失败原因。
		var original_code := str(failure_result.get("code", "CACHE_SQL_FAILED"))
		var original_detail := str(failure_result.get("detail", ""))
		var rollback_detail := str(rolled.get("detail", "unknown rollback error"))
		var merged := make_failure(
			original_code,
			"rollback failed: %s | original: %s" % [rollback_detail, original_detail]
		)
		merged.data = failure_result.get("data", {})
		return merged
	return failure_result
