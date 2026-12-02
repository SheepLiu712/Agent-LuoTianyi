extends Node
## 数据迁移控制器：把 DataTransferApi 的异步结果收敛为可观察状态。
## 不依赖任何 UI；同一时刻只允许一个操作，取消后的迟到结果不会落地。

signal changed(state: Dictionary)

const Api = preload("res://src/network/data_transfer_api.gd")

var _api: Node
var _logger: RefCounted
var _log: RefCounted
var _server := ""
var _token := ""
var _generation := 0
var _preview_cache: Dictionary = {}
var _last_result: Dictionary = {}
var _state := {
	"busy": false,
	"phase": "idle",
	"code": "",
	"detail": "",
	"progress_bytes": 0,
}


## api 可注入测试替身；默认真实的 DataTransferApi。
func _init(logger: RefCounted, api: Node = null) -> void:
	_logger = logger
	_log = logger.for_module("storage")
	_api = api if api != null else Api.new(logger)
	if _api.get_parent() == null:
		add_child(_api)
	if _api.has_signal("progress_changed"):
		_api.progress_changed.connect(_on_progress)


func set_session(server: String, token: String) -> void:
	if server != _server or token != _token:
		if _state.busy:
			cancel()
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


func export(scope: String, format: String, destination: String, directory: bool = false) -> Dictionary:
	var generation := _begin("export")
	if generation < 0:
		return _busy_failure()
	var response: Dictionary = await _api.export_data(
		_server, _token, scope, format, destination, directory
	)
	return _finish(generation, response)


func preview_import(path: String, options: Dictionary = {}) -> Dictionary:
	var generation := _begin("preview")
	if generation < 0:
		return _busy_failure()
	var response: Dictionary = await _api.preview_import(_server, _token, path, options)
	if generation == _generation and bool(response.get("ok", false)):
		_preview_cache = {
			"preview_id": str(response.data.get("preview_id", "")),
			"scope": str(response.data.get("scope", "")),
			"source_format": str(response.data.get("source_format", "")),
			"path": path,
			"options": options.duplicate(true),
			"result": response.data.duplicate(true),
		}
	return _finish(generation, response)


## preview_id 为空时复用缓存，避免提取失败后重复导入。
func commit_import(preview_id: String = "", mode: String = "merge", confirm: bool = false, extract: bool = false) -> Dictionary:
	var target_id := preview_id
	if target_id.is_empty():
		target_id = str(_preview_cache.get("preview_id", ""))
	if target_id.is_empty():
		return _reject("INVALID_PREVIEW", "请先预览要导入的文件")
	var generation := _begin("commit")
	if generation < 0:
		return _busy_failure()
	var response: Dictionary = await _api.commit_import(
		_server, _token, target_id, mode, confirm, extract
	)
	# 记忆提取失败时数据已经提交，但还需要用同一预览标识重试提取；保留缓存。
	if generation == _generation and bool(response.get("ok", false)) and not _keeps_preview(response):
		_preview_cache = {}
	return _finish(generation, response)


func download_backup(backup_id: String, destination: String, directory: bool = false) -> Dictionary:
	var generation := _begin("backup")
	if generation < 0:
		return _busy_failure()
	var response: Dictionary = await _api.download_backup(
		_server, _token, backup_id, destination, directory
	)
	return _finish(generation, response)


func cancel() -> void:
	if not _state.busy:
		return
	_generation += 1
	_api.cancel()
	_state.busy = false
	_state.phase = "cancelled"
	_state.code = "CANCELLED"
	_state.detail = "操作已取消"
	_notify()


func _begin(phase: String) -> int:
	if _state.busy:
		return -1
	_generation += 1
	_state = {
		"busy": true,
		"phase": phase,
		"code": "",
		"detail": "",
		"progress_bytes": 0,
	}
	_notify()
	return _generation


func _finish(generation: int, response: Dictionary) -> Dictionary:
	if generation != _generation:
		return {
			"ok": false,
			"code": "CANCELLED",
			"status": int(response.get("status", 0)),
			"detail": "操作已取消",
			"data": {},
		}
	var failed := not bool(response.get("ok", false))
	var code := str(response.get("code", ""))
	if failed and code != "CANCELLED":
		_log.warn("storage_file_write", {
			"operation": _state.phase,
			"phase": "rolled_back",
			"outcome": "failure",
			"code": code if not code.is_empty() else "TRANSFER_FAILED",
			"detail": str(response.get("detail", "")),
		})
	_state.busy = false
	_state.phase = "done" if not failed else "error"
	_state.code = code
	_state.detail = str(response.get("detail", ""))
	_last_result = response.duplicate(true)
	_notify()
	return response


func _reject(code: String, detail: String) -> Dictionary:
	_log.warn("storage_file_write", {
		"operation": "transfer",
		"phase": "rejected",
		"outcome": "failure",
		"code": code,
		"detail": detail,
	})
	_state.busy = false
	_state.phase = "error"
	_state.code = code
	_state.detail = detail
	_last_result = {
		"ok": false,
		"code": code,
		"status": 0,
		"detail": detail,
		"data": {},
	}
	_notify()
	return _last_result.duplicate(true)


func _busy_failure() -> Dictionary:
	return {
		"ok": false,
		"code": "BUSY",
		"status": 0,
		"detail": "已有迁移操作正在进行",
		"data": {},
	}


func _on_progress(downloaded: int, _total: int) -> void:
	if not _state.busy:
		return
	_state.progress_bytes = downloaded
	_notify()


static func _keeps_preview(response: Dictionary) -> bool:
	var data: Variant = response.get("data", {})
	if not data is Dictionary:
		return false
	var extraction: Variant = data.get("extraction", {})
	if not extraction is Dictionary:
		return false
	return str(extraction.get("status", "")) in ["failed", "unavailable"]


func _notify() -> void:
	changed.emit(get_state())


func _exit_tree() -> void:
	if _state.busy:
		_api.cancel()

