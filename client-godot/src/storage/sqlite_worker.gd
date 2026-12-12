extends Node
## 数据库工作线程：连接只属于工作线程，主线程只搬运纯数据。
## 线程只做「运输」：取命令、调用仓储、投递结果。
## 重试、幂等、待写队列等业务语义都在 MessagePersistence，
## 所以这里没有失败重放逻辑，也没有 Node 树或纹理的访问。

signal stopped

const LogSchema = preload("res://src/logging/log_schema.gd")

# 主线程门面与后台仓储共用的命令契约。
const OP_OPEN_SCOPE := "open_scope"
const OP_CLOSE_SCOPE := "close_scope"
const OP_CLEAR_HISTORY := "clear_history"
const OP_RESET_SCOPE := "reset_scope"
const OP_READ_LATEST := "read_latest"
const OP_READ_BEFORE := "read_before"
const OP_READ_SYNC_STATE := "read_sync_state"
const OP_APPLY_HISTORY_STATE := "apply_history_state"
const OP_SAVE_LOCAL := "save_local"
const OP_UPDATE_LOCAL := "update_local"
const OP_DELETE_LOCAL := "delete_local"
const OP_SAVE_PAGE := "save_page"
const OP_APPLY_COMMITTED := "apply_committed"
const OP_FLUSH := "flush"
const OP_DYNAMICS_LOAD := "dynamics_load"
const OP_DYNAMICS_SAVE_POSTS := "dynamics_save_posts"
const OP_DYNAMICS_SAVE_COMMENTS := "dynamics_save_comments"
const OP_DYNAMICS_MARK_READ := "dynamics_mark_read"
const OP_DYNAMICS_STATE := "dynamics_state"

const SLOW_READ_THRESHOLD_MS := 10
const READ_OPERATION_PREFIX := "read_"
const SHUTDOWN_TIMEOUT_MS := 5000

## 一次命令的凭据：主线程 await 它，工作线程只会投递结果。
class Ticket:
	extends RefCounted
	signal resolved(result: Dictionary)

	var result: Dictionary = {}
	var is_done := false

	func settle(value: Dictionary) -> void:
		if is_done:
			return
		result = value
		is_done = true
		resolved.emit(value)

	func wait_async() -> Dictionary:
		if not is_done:
			await resolved
		return result


var _thread: Thread
var _mutex := Mutex.new()
var _semaphore := Semaphore.new()
var _jobs: Array[Dictionary] = []
var _results: Array[Dictionary] = []
var _factory: Callable
var _logger: RefCounted
var _is_running := false
var _is_accepting := false
var _is_stopped := false


func _init(factory: Callable, logger: RefCounted) -> void:
	_factory = factory
	_logger = logger


func _process(_delta: float) -> void:
	if _results.is_empty():
		return
	_drain()


func _exit_tree() -> void:
	begin_shutdown()
	wait_to_finish()


func start() -> Dictionary:
	if _is_running:
		return _failure("STORAGE_RUNNING")
	_is_running = true
	_is_accepting = true
	_thread = Thread.new()
	if _thread.start(_run) != OK:
		_is_running = false
		_is_accepting = false
		return _failure("STORAGE_UNAVAILABLE")
	return _success()


## 未启动或正在关闭时立即失败，让调用方拿到确定的错误而不是无限等待。
func submit(operation: String, payload: Dictionary) -> Ticket:
	var ticket := Ticket.new()
	_mutex.lock()
	var available := _is_running and _is_accepting
	if available:
		_jobs.append({
			"operation": operation,
			"payload": payload.duplicate(true),
			"ticket": ticket,
		})
	_mutex.unlock()
	if not available:
		ticket.settle(_failure("STORAGE_UNAVAILABLE"))
		return ticket
	_semaphore.post()
	return ticket


func is_running() -> bool:
	return _is_running


func count_pending_jobs() -> int:
	_mutex.lock()
	var size := _jobs.size()
	_mutex.unlock()
	return size


func begin_shutdown() -> void:
	_mutex.lock()
	if not _is_running or not _is_accepting:
		_mutex.unlock()
		return
	# 关闭标志与哨兵入队必须在同一临界区：之后到达的提交立即失败，
	# 不能排在哨兵后面永远不被工作线程取走。
	_is_accepting = false
	_jobs.append({"operation": "", "payload": {}, "ticket": Ticket.new()})
	_mutex.unlock()
	_semaphore.post()


func wait_to_finish(timeout_ms: int = SHUTDOWN_TIMEOUT_MS) -> void:
	if _thread != null:
		if timeout_ms > 0 and _thread.is_alive():
			var deadline := Time.get_ticks_msec() + timeout_ms
			while _thread.is_alive() and Time.get_ticks_msec() < deadline:
				OS.delay_msec(5)
			if _thread.is_alive() and _logger != null:
				_logger.report_failure(
					"storage_worker_shutdown_timeout",
					{"ok": false, "code": "STORAGE_SHUTDOWN_TIMEOUT", "data": {}},
					{"timeout_ms": timeout_ms}
				)
		_thread.wait_to_finish()
		_thread = null
	_mutex.lock()
	_is_running = false
	_is_accepting = false
	_mutex.unlock()
	_drain()
	if _is_stopped:
		return
	_is_stopped = true
	stopped.emit()


func _run() -> void:
	var repository: RefCounted = _factory.call()
	if repository == null:
		_fail_remaining("STORAGE_UNAVAILABLE")
		return
	while true:
		_semaphore.wait()
		var job: Variant = _take_job()
		if job == null or str(job.get("operation", "")).is_empty():
			break
		var started := Time.get_ticks_usec()
		var result: Dictionary = repository.execute(
			str(job.get("operation", "")), job.get("payload", {})
		)
		result.duration_ms = int((Time.get_ticks_usec() - started) / 1000.0)
		result.operation = str(job.get("operation", ""))
		_results_push({"ticket": job.get("ticket"), "result": result})
	repository.close()


## 线程退出时仍有排队任务（异常/强制关闭）：主动结算，主线程不能无限 await。
func _fail_remaining(code: String) -> void:
	_mutex.lock()
	var remaining := _jobs.duplicate()
	_jobs.clear()
	_is_running = false
	_is_accepting = false
	_mutex.unlock()
	for job in remaining:
		if job.has("ticket"):
			_results_push({"ticket": job.get("ticket"), "result": _failure(code)})


func _take_job() -> Variant:
	_mutex.lock()
	var job: Variant = null if _jobs.is_empty() else _jobs.pop_front()
	_mutex.unlock()
	return job


func _results_push(entry: Dictionary) -> void:
	_mutex.lock()
	_results.append(entry)
	_mutex.unlock()
	# 不依赖 _process 是否开启：工作线程投递后由主线程消息队列兜底结算。
	call_deferred("_drain")


## 只在主线程调用：把工作线程的结果交回等待者。
func _drain() -> void:
	_mutex.lock()
	var entries := _results.duplicate()
	_results.clear()
	_mutex.unlock()
	for entry in entries:
		var result: Dictionary = entry.get("result", {})
		_log_result(result)
		var ticket: Variant = entry.get("ticket")
		if ticket != null:
			ticket.settle(result)


func _log_result(result: Dictionary) -> void:
	var operation := str(result.get("operation", "unknown"))
	var is_ok := bool(result.get("ok", false))
	var duration := int(result.get("duration_ms", 0))
	if (
		is_ok
		and duration < SLOW_READ_THRESHOLD_MS
		and operation.begins_with(READ_OPERATION_PREFIX)
	):
		return
	var code := str(result.get("code", "OK" if is_ok else "UNKNOWN"))
	# 删除/对账之后的状态补写会命中已不存在的行，这是幂等的可预期结果。
	var expected_missing := code in ["LOCAL_MESSAGE_MISSING", "POST_MISSING"]
	var transaction: Variant = result.get("transaction")
	var fields := {
		"scope": "sqlite",
		"operation": operation,
		"outcome": "success" if is_ok else "failure",
		"duration_ms": duration,
		"queue_depth": count_pending_jobs(),
		"code": code,
		"detail": str(result.get("detail", "")),
		"phase": "complete",
		"level": "INFO" if is_ok or expected_missing else "ERROR",
	}
	if transaction is Dictionary:
		fields.transaction_id = str(transaction.get("transaction_id", ""))
		fields.phase = str(transaction.get("phase", "unknown"))
	_logger.record_as("storage", "storage_sqlite_operation", fields)
	if code == "STALE_SCOPE":
		_logger.record_as("storage", "storage_scope_guard", {
			"scope": "sqlite",
			"operation": "db_scope_guard",
			"outcome": "denied",
			"duration_ms": 0,
			"code": "STALE_SCOPE",
			"phase": "complete",
			"subject": LogSchema.hash_subject("", "db"),
			"level": "WARN",
		})


static func _failure(code: String) -> Dictionary:
	return {"ok": false, "code": code, "data": {}}


static func _success(data: Dictionary = {}) -> Dictionary:
	return {"ok": true, "code": "OK", "data": data}
