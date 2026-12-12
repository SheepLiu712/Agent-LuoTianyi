extends Node
## 数据迁移控制器：把 DataTransferApi 的异步结果收敛为可观察状态。
## 不依赖任何 UI；同一时刻只允许一个操作，取消后的迟到结果不会落地。

signal export_finished
signal transfer_state_changed(state: Dictionary)

enum TransferPhase { IDLE, EXPORT, PREVIEW, COMMIT, BACKUP, DONE, ERROR, CANCELLED }

const ClientLog = preload("res://src/logging/client_log.gd")
const ModuleLogger = preload("res://src/logging/module_logger.gd")
const DETAIL_INVALID_PREVIEW := "请先预览要导入的文件"
const DETAIL_BUSY := "已有迁移操作正在进行"
const DETAIL_CANCELLED := "操作已取消"
const PHASE_NAMES: Dictionary[int, String] = {
	TransferPhase.IDLE: "idle",
	TransferPhase.EXPORT: "export",
	TransferPhase.PREVIEW: "preview",
	TransferPhase.COMMIT: "commit",
	TransferPhase.BACKUP: "backup",
	TransferPhase.DONE: "done",
	TransferPhase.ERROR: "error",
	TransferPhase.CANCELLED: "cancelled",
}
const DataTransferApi = preload("res://src/network/data_transfer_api.gd")

const CODE_BUSY := "BUSY"
const CODE_CANCELLED := "CANCELLED"
const CODE_INVALID_PREVIEW := "INVALID_PREVIEW"
const CODE_TRANSFER_FAILED := "TRANSFER_FAILED"

var _api: DataTransferApi
var _log: ModuleLogger
var _server := ""
var _token := ""
var _generation := 0
var _preview_cache: Dictionary = {}
var _last_result: Dictionary = {}
var _state := _idle_state()
var _is_exiting := false


## 注入 API 端口，未指定时创建默认 HTTP 客户端。
func _init(logger: ClientLog, api: DataTransferApi = null) -> void:
	_log = logger.create_module_logger("storage")
	_api = api if api != null else DataTransferApi.new(logger)
	if _api.get_parent() == null:
		add_child(_api)
	_api.progress_changed.connect(_on_progress)


func _exit_tree() -> void:
	_is_exiting = true
	_generation += 1
	_api.cancel()


static func _make_failure_result(code: String, detail: String) -> Dictionary:
	return {"ok": false, "code": code, "status": 0, "detail": detail, "data": {}}


static func _idle_state(phase: TransferPhase = TransferPhase.IDLE) -> Dictionary:
	return {"is_busy": false, "phase": phase, "code": "", "detail": "", "progress_bytes": 0}


func set_session(server: String, token: String) -> void:
	if server != _server or token != _token:
		cancel()
		_generation += 1
		_state = _idle_state()
		_preview_cache = {}
		_last_result = {}
	_server = server
	_token = token


func start(session: Dictionary) -> void:
	set_session(str(session.get("server", "")), str(session.get("message_token", "")))


func get_state() -> Dictionary:
	return _state.duplicate(true)


## 最近一次操作的完整结果（失败时保留 backup_id 等受控字段）。
func get_result() -> Dictionary:
	return _last_result.duplicate(true)


## 已缓存的预览结果，供提交失败后重试。
func get_preview() -> Dictionary:
	return _preview_cache.duplicate(true)


func has_preview() -> bool:
	return not str(_preview_cache.get("preview_id", "")).is_empty()


func is_index_pending() -> bool:
	return bool(_preview_cache.get("index_pending", false))


func discard_preview() -> void:
	if not is_index_pending():
		_preview_cache = {}


func export_async(scope: String, format: String, destination: String, is_directory: bool = false) -> Dictionary:
	var generation := _begin(TransferPhase.EXPORT)
	if generation < 0:
		return _busy_failure()
	var response: Dictionary = await _api.export_data_async(_server, _token, scope, format, destination, is_directory)
	# 请求到达服务端后，即使本地保存失败或下载被取消，旧聊天绑定也可能已失效。
	if generation == _generation and is_inside_tree() and _api.was_download_requested():
		export_finished.emit()
	return _finish(generation, response)


func preview_import_async(path: String, options: Dictionary = {}) -> Dictionary:
	var generation := _begin(TransferPhase.PREVIEW)
	if generation < 0:
		return _busy_failure()
	discard_preview()
	var response: Dictionary = await _api.preview_import_file_async(_server, _token, path, options)
	if generation == _generation and is_inside_tree() and bool(response.get("ok", false)):
		var response_data: Dictionary = response.get("data", {})
		_preview_cache = {
			"preview_id": str(response_data.get("preview_id", "")),
			"scope": str(response_data.get("scope", "")),
			"source_format": str(response_data.get("source_format", "")),
			"path": path,
			"options": options.duplicate(true),
			"result": response_data.duplicate(true),
		}
	return _finish(generation, response)


## preview_id 为空时复用缓存，提交失败时可沿用原预览标识重试。
func commit_import_async(
	preview_id: String = "", mode: String = "merge", is_confirmed: bool = false
) -> Dictionary:
	if _state.get("is_busy", false):
		return _busy_failure()
	var target_id := preview_id
	if is_index_pending():
		# 按原回执续建索引，禁止再次提交替换操作。
		target_id = str(_preview_cache.preview_id)
		mode = "merge"
		is_confirmed = false
	if target_id.is_empty():
		target_id = str(_preview_cache.get("preview_id", ""))
	if target_id.is_empty():
		return _reject(CODE_INVALID_PREVIEW, DETAIL_INVALID_PREVIEW)
	var generation := _begin(TransferPhase.COMMIT)
	if generation < 0:
		return _busy_failure()
	var response: Dictionary = await _api.commit_import_async(
		_server, _token, target_id, mode, is_confirmed
	)
	if (
		generation == _generation
		and is_inside_tree()
		and bool(response.get("ok", false))
	):
		_preview_cache = {}
	return _finish(generation, response)


func download_backup_async(backup_id: String, destination: String, is_directory: bool = false) -> Dictionary:
	var generation := _begin(TransferPhase.BACKUP)
	if generation < 0:
		return _busy_failure()
	var response: Dictionary = await _api.download_backup_async(_server, _token, backup_id, destination, is_directory)
	return _finish(generation, response)


func cancel() -> void:
	if not _state.get("is_busy"):
		return
	var reconnect: bool = _state.phase == TransferPhase.EXPORT and _api.was_download_requested()
	_generation += 1
	_api.cancel()
	if reconnect:
		export_finished.emit()
	_state["is_busy"] = false
	_state["phase"] = TransferPhase.CANCELLED
	_state["code"] = CODE_CANCELLED
	_state["detail"] = DETAIL_CANCELLED
	_notify()


func _begin(phase: TransferPhase) -> int:
	if not is_inside_tree():
		return -1
	if _state.get("is_busy"):
		return -1
	_generation += 1
	_state = _idle_state(phase)
	_state["is_busy"] = true
	_notify()
	return _generation


func _remember_pending_restore(response: Dictionary) -> void:
	var data: Dictionary = response.get("data", {})
	if data.get("committed") != true or data.get("failed_phase") != "index":
		return
	var key: Variant = data.get("preview_id")
	if data.get("code") == "USER_DATA_TRANSFER_RESTORE_PENDING":
		if not key is String or key.is_empty() or data.get("scope") not in DataTransferApi.SCOPES:
			return
		_preview_cache = {"preview_id": key, "scope": data.scope}
	elif _state.phase != TransferPhase.COMMIT or not has_preview():
		return
	_preview_cache["index_pending"] = true
	_preview_cache["backup_id"] = data.get("backup_id", "")


func _finish(generation: int, response: Dictionary) -> Dictionary:
	if generation != _generation or not is_inside_tree():
		return {
			"ok": false,
			"code": CODE_CANCELLED,
			"status": int(response.get("status", 0)),
			"detail": DETAIL_CANCELLED,
			"data": {},
		}
	var has_failed := not bool(response.get("ok", false))
	var code := str(response.get("code", ""))
	if has_failed and code != CODE_CANCELLED:
		_remember_pending_restore(response)
		(
			_log
			. warn(
				"storage_file_write",
				{
					"operation": PHASE_NAMES.get(_state.get("phase", TransferPhase.IDLE), "idle"),
					"phase": "rolled_back",
					"outcome": "failure",
					"code": code if not code.is_empty() else CODE_TRANSFER_FAILED,
					"detail": str(response.get("detail", "")),
				}
			)
		)
	_state["is_busy"] = false
	_state["phase"] = TransferPhase.DONE if not has_failed else TransferPhase.ERROR
	_state["code"] = code
	_state["detail"] = str(response.get("detail", ""))
	_last_result = response.duplicate(true)
	_notify()
	return response


func _reject(code: String, detail: String) -> Dictionary:
	(
		_log
		. warn(
			"storage_file_write",
			{
				"operation": "transfer",
				"phase": "rejected",
				"outcome": "failure",
				"code": code,
				"detail": detail,
			}
		)
	)
	_state["is_busy"] = false
	_state["phase"] = TransferPhase.ERROR
	_state["code"] = code
	_state["detail"] = detail
	_last_result = _make_failure_result(code, detail)
	_notify()
	return _last_result.duplicate(true)


func _busy_failure() -> Dictionary:
	return _make_failure_result(CODE_BUSY, DETAIL_BUSY)


func _on_progress(downloaded: int, _total: int) -> void:
	if not _state.get("is_busy"):
		return
	_state["progress_bytes"] = downloaded
	_notify()


func _notify() -> void:
	if not _is_exiting:
		transfer_state_changed.emit(get_state())
