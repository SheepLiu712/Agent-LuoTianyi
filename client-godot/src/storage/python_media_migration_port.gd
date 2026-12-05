extends Node
## Python 媒体导入端口：界面只依赖这里的选择、扫描与进度语义，
## 不接触文件系统，也不知道缓存文件名与线程细节。
## 默认实现是 null-object：未注入服务时所有操作返回不可用。

signal progress_changed(state: Dictionary)
## `ids` 只包含本次真正写入缓存的条目；`kind` 取 `KIND_AUDIO` 或 `KIND_IMAGE`。
signal items_imported(kind: String, ids: Array[String])

## 运行状态机。`get_state()["mode"]` 始终返回 `mode_text()` 的字符串形式。
enum RunMode { IDLE, BULK, INCREMENTAL, DONE, UNAVAILABLE }

const KIND_AUDIO := "audio"
const KIND_IMAGE := "image"
const CODE_TARGET_MISSING := "TARGET_MISSING"
const CODE_TARGET_INVALID := "TARGET_INVALID"
const CODE_SOURCE_NOT_FOUND := "SOURCE_NOT_FOUND"
const CODE_STORAGE_UNAVAILABLE := "STORAGE_UNAVAILABLE"
const CODE_SOURCE_EMPTY := "SOURCE_EMPTY"
const CODE_PARTIAL := "PARTIAL"
const UNAVAILABLE_CODES: Array[String] = [
	CODE_TARGET_MISSING, CODE_TARGET_INVALID, CODE_SOURCE_NOT_FOUND, CODE_STORAGE_UNAVAILABLE,
]

## 注入设置存储；端口自身不决定持久化位置。
func set_settings(_store: Resource) -> void:
	pass


## 注入当前登录会话提供者，用于推导目标缓存作用域。
func set_scope_provider(_provider: Callable) -> void:
	pass


## 注入音频与图片缓存目录提供者；目录随账号切换而变化。
func bind(_audio_directory: Callable, _images_directory: Callable) -> void:
	pass


## 注入模块日志器；未注入时实现必须静默跳过日志。
func set_logger(_logger: RefCounted) -> void:
	pass


## 选定 Python 客户端 exe 或目录，并返回与 `scan()` 相同的扫描结果。
func set_target(_path: String) -> Dictionary:
	return _unavailable_scan()


## 重新扫描目标；返回键：
## `ok`、`code`、`has_previous_import`、`pending_audio_count`、
## `pending_image_count`、`already_imported`，成功时另含
## `audio_count`、`image_count`、`unmatched_count`、`audio_dir`、`images_dir`、
## `has_audio`、`has_images`、`account`、`cache` 与 `cache_scope_mismatch`。
func scan() -> Dictionary:
	return _unavailable_scan()


## 进度快照；键固定为：
## `mode`（`RunMode` 文本）、`busy`、`total`、`done`、`imported`、`skipped`、
## `failed`、`code`、`audio_total`、`audio_done`、`image_total`、`image_done`、
## `target`、`mismatch`、`scan`。
func get_state() -> Dictionary:
	return {
		"mode": mode_text(RunMode.UNAVAILABLE),
		"busy": false,
		"total": 0,
		"done": 0,
		"imported": 0,
		"skipped": 0,
		"failed": 0,
		"code": "UNAVAILABLE",
		"audio_total": 0,
		"audio_done": 0,
		"image_total": 0,
		"image_done": 0,
		"target": "",
		"mismatch": false,
		"scan": {},
	}


## 全量导入当前扫描到的语音与图片。
func request_import() -> void:
	pass


## 只导入刚进入视野的语音 id；图片仍由历史图片缓存按需兜底。
func request_ids(_ids: Array[String]) -> void:
	pass


func get_target_path() -> String:
	return ""


func get_images_directory() -> String:
	return ""


func is_busy() -> bool:
	return false


func stop() -> void:
	pass


static func mode_text(mode: int) -> String:
	match mode:
		RunMode.BULK:
			return "bulk"
		RunMode.INCREMENTAL:
			return "incremental"
		RunMode.DONE:
			return "done"
		RunMode.UNAVAILABLE:
			return "unavailable"
		_:
			return "idle"


static func _unavailable_scan() -> Dictionary:
	return {
		"ok": false,
		"code": "UNAVAILABLE",
		"has_previous_import": false,
		"pending_audio_count": 0,
		"pending_image_count": 0,
		"already_imported": false,
	}
