extends "res://src/storage/history_image_source.gd"
## 账号作用域历史图片缓存：本地 `.image` 缓存、网络下载队列、内存缩略图与 LRU 配额。
## 源抽象与 null-object 默认实现位于 `history_image_source.gd`。

signal capacity_changed

const HistoryImageDecoder = preload("res://src/storage/history_image_decoder.gd")
const ImagePresentation = preload("res://src/media/image_presentation.gd")
const AccountScope = preload("res://src/domain/account_scope.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const AtomicFileWriter = preload("res://src/storage/atomic_file_writer.gd")
const LogSchema = preload("res://src/logging/log_schema.gd")
const LogEvents = preload("res://src/logging/log_events.gd")

const ImageAttachment = preload("res://src/media/image_attachment.gd")
const ClientLog = preload("res://src/logging/client_log.gd")

const MAX_CONCURRENT_DOWNLOADS := 3
const THUMBNAIL_MAX_SIDE := 480.0
const MAX_RECENT_STATES := 24

var _download_factory := Callable()
var _root: String
var _logger: ClientLog
var _session: Dictionary = {}
var _directory := ""
var _generation := 0
var _states: Dictionary = {}
var _active: Dictionary = {}
var _queue: Array[String] = []
var _recent: Array[String] = []
var _volatile: Dictionary = {}


func _init(
	root: String,
	logger: ClientLog,
	download_factory: Callable = Callable()
) -> void:
	_download_factory = download_factory
	_root = root
	_logger = logger


func _exit_tree() -> void:
	stop()


func get_directory() -> String:
	return _directory


func get_root() -> String:
	return _root


func is_busy() -> bool:
	return not _active.is_empty() or not _queue.is_empty()


func set_root(new_root: String) -> void:
	var root := new_root.strip_edges().replace("\\", "/").trim_suffix("/")
	if root.is_empty() or root == _root:
		return
	var session := _session.duplicate()
	_root = root
	if session.is_empty():
		return
	session["message_token"] = str(session.get("token", ""))
	start(session)


## 批量导入后让已加载的气泡重新问一次磁盘；无状态的条目会直接命中新缓存。
func refresh(ids: Array[String]) -> void:
	for value in ids:
		var id := str(value)
		if id.is_empty():
			continue
		_states.erase(id)
		_volatile.erase(id)
		ensure_loaded(id)


func start(session: Dictionary) -> void:
	stop()
	var server := ServerAddress.normalize(str(session.get("server", "")))
	var username := str(session.get("username", ""))
	var token := str(session.get("message_token", ""))
	if server.is_empty() or username.is_empty() or token.is_empty():
		return
	if not ServerAddress.allows_insecure(server):
		return
	var scope := AccountScope.cache_key(session)
	if scope.is_empty():
		return
	_session = {
		"server": server, "username": username, "token": token,
		"user_id": session["user_id"], "character_id": session.get("character_id", AccountScope.Character.DEFAULT_ID),
	}
	_directory = _root.path_join(scope)
	capacity_changed.emit()


func cancel_downloads() -> void:
	var pending := _active.keys() + _queue
	_cancel_requests()
	for id in pending:
		_error(id, "CANCELLED")


func _cancel_requests() -> void:
	_generation += 1
	for http in _active.values():
		http.cancel()
		http.queue_free()
	_active.clear()
	_queue.clear()


func stop() -> void:
	_cancel_requests()
	_states.clear()
	_recent.clear()
	_volatile.clear()
	_session.clear()
	_directory = ""


func get_state(id: String) -> Dictionary:
	var state: Dictionary = _states.get(id, _make_state(STATUS_IDLE))
	return state.duplicate()


func store_local(id: String, bytes: PackedByteArray) -> Error:
	if id.is_empty() or _session.is_empty():
		return ERR_UNCONFIGURED
	var image := _decode(bytes)
	if image == null:
		return ERR_INVALID_DATA
	var result := _save(id, bytes)
	if result != OK:
		_volatile[id] = image
	_ready_image(
		id, image, "" if result == OK else "CACHE_WRITE_FAILED"
	)
	return result


func ensure_loaded(id: String) -> void:
	if id.is_empty() or _session.is_empty() or _states.has(id):
		return
	var cached := _cached(id)
	if cached != null:
		_ready_image(id, cached, "")
		return
	_states[id] = _make_state(STATUS_LOADING)
	history_image_state_changed.emit(id, get_state(id))
	_queue.append(id)
	_pump()


## 媒体淘汰后，未确认消息仍可直接从待发内容显示。
func ensure_local(id: String, encoded: String = "") -> void:
	if id.is_empty() or _session.is_empty() or _states.has(id):
		return
	var cached := _cached(id)
	if cached == null and not encoded.is_empty():
		cached = _decode(Marshalls.base64_to_raw(encoded))
		if cached != null:
			_volatile[id] = cached
	if cached == null:
		_error(id, "IMAGE_MISSING")
		return
	_ready_image(id, cached, "")


func retry(id: String) -> void:
	if str(get_state(id).get(KEY_STATUS, "")) == STATUS_ERROR:
		_states.erase(id)
		ensure_loaded(id)


func preview(id: String, encoded: String = "") -> Texture2D:
	return _preview_texture(id, _preview_bytes(id, encoded))


func _preview_bytes(id: String, encoded: String) -> PackedByteArray:
	var bytes := _read_cached_file(id)
	if bytes.is_empty() and not encoded.is_empty():
		return Marshalls.base64_to_raw(encoded)
	return bytes


func _preview_texture(id: String, bytes: PackedByteArray) -> Texture2D:
	var image: Image = _volatile.get(id)
	if image == null and not bytes.is_empty():
		image = _decode(bytes)
	if image == null:
		_error(id, "INVALID_IMAGE")
		return null
	return ImageTexture.create_from_image(image)


## 图片窗口需要原始字节播放 GIF，气泡仍使用静态缩略预览。
func preview_visual(id: String, encoded: String = "") -> Variant:
	var bytes := _preview_bytes(id, encoded)
	if not bytes.is_empty() and ImageAttachment.detect_mime(bytes) == "image/gif":
		var visual: Variant = ImagePresentation.create_from_bytes(bytes, "image/gif")
		if visual != null:
			return visual
	return _preview_texture(id, bytes)


func _make_state(
	status: String,
	texture: Texture2D = null,
	original_size: Vector2i = Vector2i.ZERO,
	code: String = ""
) -> Dictionary:
	return {
		KEY_STATUS: status,
		KEY_TEXTURE: texture,
		KEY_ORIGINAL_SIZE: original_size,
		KEY_CODE: code,
	}


func _cached(id: String) -> Image:
	var bytes := _read_cached_file(id)
	if bytes.is_empty():
		return null
	var image := _decode(bytes)
	if image == null:
		DirAccess.remove_absolute(_path(id))
	return image


func _read_cached_file(id: String) -> PackedByteArray:
	if _directory.is_empty():
		return PackedByteArray()
	var path := _path(id)
	if not FileAccess.file_exists(path):
		return PackedByteArray()
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return PackedByteArray()
	var length := file.get_length()
	if length > HistoryImageDecoder.MAX_BYTES:
		file.close()
		DirAccess.remove_absolute(path)
		return PackedByteArray()
	var bytes := file.get_buffer(length)
	file.close()
	if bytes.size() != length:
		return PackedByteArray()
	var error := AtomicFileWriter.write_text(path + ".used", "")
	if error != OK:
		push_error("无法记录图片访问时间：%s" % error_string(error))
	return bytes


func _pump() -> void:
	while (
		_active.size() < MAX_CONCURRENT_DOWNLOADS
		and not _queue.is_empty()
	):
		var id: String = _queue.pop_front()
		if not _download_factory.is_valid():
			_error(id, "NETWORK_ERROR", "image downloader is not configured")
			continue
		_download_async(id)


func _download_async(id: String) -> void:
	var api: Node = _download_factory.call()
	var generation := _generation
	_active[id] = api
	add_child(api)
	var response: Dictionary = await api.download_image_async(_session, id)
	if generation != _generation or not is_inside_tree():
		if _active.get(id) == api:
			_active.erase(id)
		if is_instance_valid(api):
			api.queue_free()
		return
	if _active.get(id) == api:
		_active.erase(id)
	api.queue_free()
	var trace_id := str(response.get("trace_id", ""))
	if bool(response.get("ok", false)):
		var data: Dictionary = response.get("data", {})
		var bytes: PackedByteArray = data.get("bytes", PackedByteArray())
		_decode_fetched(id, bytes, trace_id)
	else:
		_error(
			id,
			str(response.get("code", "NETWORK_ERROR")),
			str(response.get("detail", "")),
			trace_id,
		)
	_pump()


func _decode_fetched(
	id: String, body: PackedByteArray, trace_id: String
) -> void:
	var decode_started := Time.get_ticks_usec()
	var image := _decode(body)
	var code := "OK" if image != null else "INVALID_IMAGE"
	_log_performance(
		"decode",
		Time.get_ticks_usec() - decode_started,
		body.size(),
		"success" if image != null else "failure",
		trace_id,
		code,
	)
	if image == null:
		_error(id, "INVALID_IMAGE", "image payload could not be decoded", trace_id)
		return
	var saved := _save(id, body)
	if saved != OK:
		_volatile[id] = image
	_ready_image(
		id, image, "" if saved == OK else "CACHE_WRITE_FAILED"
	)


func _ready_image(id: String, image: Image, code: String) -> void:
	var thumb: Image = image.duplicate()
	var scale := minf(
		1.0, THUMBNAIL_MAX_SIDE / maxi(image.get_width(), image.get_height())
	)
	if scale < 1.0:
		thumb.resize(
			maxi(1, int(image.get_width() * scale)),
			maxi(1, int(image.get_height() * scale)),
		)
	_states[id] = _make_state(
		STATUS_READY,
		ImageTexture.create_from_image(thumb),
		image.get_size(),
		code,
	)
	_recent.erase(id)
	_recent.append(id)
	while _recent.size() > MAX_RECENT_STATES:
		var old: String = _recent.pop_front()
		_states.erase(old)
		_volatile.erase(old)
	history_image_state_changed.emit(id, get_state(id))
	if _logger != null:
		_logger.record_as("storage", "storage_history_image_ready", {
			"scope": "file",
			"operation": "image_fetch",
			"outcome": "success" if code.is_empty() else "failure",
			"duration_ms": 0,
			"reply_id": id,
			"code": "OK" if code.is_empty() else code,
			"phase": LogSchema.PHASE_COMPLETE,
		})


func _error(
	id: String,
	code: String,
	detail: String = "",
	trace_id: String = ""
) -> void:
	_states[id] = _make_state(STATUS_ERROR, null, Vector2i.ZERO, code)
	history_image_state_changed.emit(id, get_state(id))
	if _logger == null:
		return
	var fields := {
		"scope": "file",
		"operation": "image_fetch",
		"outcome": "failure",
		"duration_ms": 0,
		"reply_id": id,
		"code": code,
		"detail": detail,
		"phase": LogSchema.PHASE_ERROR,
		"level": "ERROR",
	}
	if not trace_id.is_empty():
		fields["trace_id"] = trace_id
	_logger.record_as("storage", "storage_history_image_failed", fields)


func _save(id: String, bytes: PackedByteArray) -> Error:
	var started := Time.get_ticks_usec()
	var transaction_id := LogSchema.new_transaction_id()
	var error := DirAccess.make_dir_recursive_absolute(_directory)
	if error != OK:
		_log_transaction(
			transaction_id, "history_image_save", false, started, error
		)
		return error
	var path := _path(id)
	error = AtomicFileWriter.write_bytes(path, bytes)
	_log_transaction(
		transaction_id, "history_image_save", error == OK, started, error
	)
	if error == OK:
		capacity_changed.emit()
	return error


func _log_performance(
	operation: String,
	duration_us: int,
	bytes: int,
	outcome: String,
	trace_id: String,
	code: String
) -> void:
	var fields := {
		"scope": "file",
		"operation": operation,
		"outcome": outcome,
		"duration_ms": floori(float(duration_us) / 1000.0),
		"bytes": bytes,
		"code": code,
		"phase": LogSchema.PHASE_COMPLETE,
	}
	if not trace_id.is_empty():
		fields["trace_id"] = trace_id
	if _logger == null:
		return
	_logger.record_as("storage", "storage_image_operation", fields)


func _log_transaction(
	transaction_id: String,
	operation: String,
	success: bool,
	started: int,
	error: int
) -> void:
	if _logger == null:
		return
	LogEvents.record_file_transaction(
		_logger, "history", operation, transaction_id, success, started,
		"OK" if success else "CACHE_WRITE_FAILED",
		{"detail": "" if success else error_string(error)},
	)


func _path(id: String) -> String:
	return _directory.path_join(id.sha256_text() + ".image")


func _decode(bytes: PackedByteArray) -> Image:
	return HistoryImageDecoder.decode(bytes)
