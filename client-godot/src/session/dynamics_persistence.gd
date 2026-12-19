extends RefCounted
## 动态持久化门面：控制器唯一知道「要写库」的地方。
## 与聊天共用同一个 ScopeSession，不重复开库；行转 DTO 在存储层完成。

const POST_LIMIT := 500
const COMMENT_LIMIT := 1000
const RETENTION_DAYS: Array[int] = [30, 90, 365]
const DEFAULT_RETENTION_DAYS := 90
const ScopeSession = preload("res://src/storage/scope_session.gd")
const SQLiteWorker = preload("res://src/storage/sqlite_worker.gd")
const Result = preload("res://src/domain/result.gd")
const OP_LOAD = SQLiteWorker.OP_DYNAMICS_LOAD
const OP_SAVE_POSTS = SQLiteWorker.OP_DYNAMICS_SAVE_POSTS
const OP_SAVE_COMMENTS = SQLiteWorker.OP_DYNAMICS_SAVE_COMMENTS
const OP_MARK_READ = SQLiteWorker.OP_DYNAMICS_MARK_READ
const OP_STATE = SQLiteWorker.OP_DYNAMICS_STATE
const CODE_CANCELLED := "CANCELLED"
const CODE_STORAGE_UNAVAILABLE := "STORAGE_UNAVAILABLE"

var _scope_session: ScopeSession
var _retention_days := DEFAULT_RETENTION_DAYS
var _generation := 0


func _init(scope_session: ScopeSession = null) -> void:
	_scope_session = scope_session


static func _failure(code: String) -> Dictionary:
	return Result.fail(code)


func set_retention_days(days: int) -> void:
	if days in RETENTION_DAYS:
		_retention_days = days


func invalidate_session() -> void:
	_generation += 1


func is_open() -> bool:
	return _scope_session != null and _scope_session.is_open()


func scope() -> String:
	return "" if _scope_session == null else str(_scope_session.scope())


func open_scope_async(root: String, scope: String) -> Dictionary:
	if _scope_session == null:
		return _failure(CODE_STORAGE_UNAVAILABLE)
	var generation := _generation
	var result: Dictionary = await _scope_session.ensure_open_async(root, scope)
	if generation != _generation:
		return _failure(CODE_CANCELLED)
	return result


func load_posts_async(limit: int = POST_LIMIT) -> Dictionary:
	return await _submit_async(OP_LOAD, {"limit": limit, "retention_days": _retention_days})


func load_summary_async() -> Dictionary:
	return await _submit_async(OP_LOAD, {"summary_only": true, "retention_days": _retention_days})


func load_comments_async(post_id: String, limit: int = COMMENT_LIMIT) -> Dictionary:
	return await _submit_async(OP_LOAD, {"post_id": post_id, "limit": limit, "retention_days": _retention_days})


func save_posts_async(rows: Array[Dictionary], options: Dictionary = {}) -> Dictionary:
	var payload: Dictionary = {
		"rows": rows.duplicate(true),
		"prune": bool(options.get("prune", true)),
		"retention_days": _retention_days,
	}
	return await _submit_async(OP_SAVE_POSTS, payload)


func save_comments_async(post_id: String, rows: Array[Dictionary], options: Dictionary = {}) -> Dictionary:
	var payload: Dictionary = {
		"post_id": post_id,
		"rows": rows.duplicate(true),
		"cursor": str(options.get("cursor", "")),
		"has_more": bool(options.get("has_more", false)),
		"mark_synced": bool(options.get("mark_synced", false)),
		"user_written": bool(options.get("user_written", false)),
	}
	return await _submit_async(OP_SAVE_COMMENTS, payload)


func mark_post_read_async(post_id: String) -> Dictionary:
	return await _submit_async(OP_MARK_READ, {"post_id": post_id})


func mark_all_read_async() -> Dictionary:
	return await _submit_async(OP_MARK_READ, {})


func write_state_async(patch: Dictionary) -> Dictionary:
	return await _submit_async(OP_STATE, {"patch": patch.duplicate(true)})


func _submit_async(operation: String, payload: Dictionary) -> Dictionary:
	if not is_open():
		return _failure(CODE_STORAGE_UNAVAILABLE)
	var request: Dictionary = payload.duplicate(true)
	request["scope"] = scope()
	var generation := _generation
	var result: Dictionary = await _scope_session.submit_async(operation, request)
	if generation != _generation:
		return _failure(CODE_CANCELLED)
	return result
