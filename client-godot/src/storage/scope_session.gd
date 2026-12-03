extends RefCounted
## 账号作用域的唯一打开者：聊天与动态共用同一条工作线程连接。
## ensure_open_async 对同一 root + scope 幂等；数据库命令必须经 submit_async 校验作用域。

const SQLiteWorker = preload("res://src/storage/sqlite_worker.gd")
const OP_OPEN_SCOPE = SQLiteWorker.OP_OPEN_SCOPE
const OP_CLOSE_SCOPE = SQLiteWorker.OP_CLOSE_SCOPE
const OP_RESET_SCOPE = SQLiteWorker.OP_RESET_SCOPE
const CODE_STORAGE_UNAVAILABLE := "STORAGE_UNAVAILABLE"
const CODE_INVALID_INPUT := "INVALID_INPUT"
const CODE_STALE_SCOPE := "STALE_SCOPE"

signal _open_completed

var _worker: SQLiteWorker
var _root := ""
var _scope := ""
var _metadata: Dictionary = {}
var _is_open := false
var _epoch := 0
var _opening := false
var _open_root := ""
var _open_scope := ""
var _open_result: Dictionary = {}


func _init(worker: SQLiteWorker = null) -> void:
	_worker = worker


func attach(worker: SQLiteWorker) -> void:
	_epoch += 1
	_worker = worker
	_clear_state()


func is_open() -> bool:
	return _is_open and _worker != null and is_instance_valid(_worker) and _worker.is_running()


func scope() -> String:
	return _scope


func metadata() -> Dictionary:
	return _metadata.duplicate(true)


func ensure_open_async(root: String, scope: String) -> Dictionary:
	if _is_open and _scope == scope and _root == root:
		return _success(_metadata.duplicate(true))
	if _opening:
		return await _await_open_async(root, scope)
	_epoch += 1
	var worker := _worker
	var epoch := _epoch
	if not _worker_is_running(worker):
		return _failure(CODE_STORAGE_UNAVAILABLE)
	if scope.is_empty() or root.is_empty():
		return _failure(CODE_INVALID_INPUT)
	_opening = true
	_open_root = root
	_open_scope = scope
	_open_result = {}
	var result: Dictionary = await worker.submit(OP_OPEN_SCOPE, {"root": root, "scope": scope}).wait_async()
	if not _is_current(worker, epoch):
		_open_result = _failure(CODE_STALE_SCOPE)
		_finish_open()
		return _open_result.duplicate(true)
	if not result.get("ok", false):
		_clear_state()
		_open_result = result.duplicate(true)
		_finish_open()
		return _open_result.duplicate(true)
	_root = root
	_scope = scope
	_metadata = result.get("data", {}).duplicate(true)
	_is_open = true
	_open_result = _success(_metadata.duplicate(true))
	_finish_open()
	return _open_result.duplicate(true)


func _finish_open() -> void:
	_opening = false
	_open_root = ""
	_open_scope = ""
	_open_completed.emit()


func _await_open_async(root: String, scope: String) -> Dictionary:
	if _open_root != root or _open_scope != scope:
		await _open_completed
		return await ensure_open_async(root, scope)
	await _open_completed
	if _is_open and _scope == scope and _root == root:
		return _success(_metadata.duplicate(true))
	if not _open_result.is_empty():
		return _open_result.duplicate(true)
	return _failure(CODE_STALE_SCOPE)


func close_scope_async() -> Dictionary:
	_epoch += 1
	var worker := _worker
	var epoch := _epoch
	if not _worker_is_running(worker) or _scope.is_empty():
		_clear_state()
		return _success()
	var result: Dictionary = await worker.submit(OP_CLOSE_SCOPE, {"scope": _scope}).wait_async()
	if not _is_current(worker, epoch):
		return _failure(CODE_STALE_SCOPE)
	_clear_state()
	return result


func reset_scope_async() -> Dictionary:
	var worker := _worker
	var epoch := _epoch
	if not is_open():
		return _failure(CODE_STORAGE_UNAVAILABLE)
	if _scope.is_empty():
		return _failure(CODE_INVALID_INPUT)
	var result: Dictionary = await worker.submit(OP_RESET_SCOPE, {"scope": _scope}).wait_async()
	if not _is_current(worker, epoch):
		return _failure(CODE_STALE_SCOPE)
	if result.get("ok", false):
		_metadata = result.get("data", {}).duplicate(true)
	return result


func submit_async(operation: String, payload: Dictionary) -> Dictionary:
	if not is_open():
		return _failure(CODE_STORAGE_UNAVAILABLE)
	var worker := _worker
	var epoch := _epoch
	var request := payload.duplicate(true)
	request["scope"] = _scope
	var result: Dictionary = await worker.submit(operation, request).wait_async()
	if not _is_current(worker, epoch):
		return _failure(CODE_STALE_SCOPE)
	return result


func submit_ticket(operation: String, payload: Dictionary) -> SQLiteWorker.Ticket:
	if not is_open():
		return null
	var request := payload.duplicate(true)
	request["scope"] = _scope
	return _worker.submit(operation, request)


func _worker_is_running(worker: SQLiteWorker) -> bool:
	return worker != null and is_instance_valid(worker) and worker.is_running()


func _is_current(worker: SQLiteWorker, epoch: int) -> bool:
	return _worker_is_running(worker) and worker == _worker and epoch == _epoch


func _clear_state() -> void:
	_root = ""
	_scope = ""
	_metadata = {}
	_is_open = false


static func _failure(code: String) -> Dictionary:
	return {"ok": false, "code": code, "data": {}}


static func _success(data: Dictionary = {}) -> Dictionary:
	return {"ok": true, "code": "OK", "data": data}
