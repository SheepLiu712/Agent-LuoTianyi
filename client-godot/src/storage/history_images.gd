extends "res://src/storage/history_image_source.gd"
const Codec = preload("res://src/storage/history_image_codec.gd")
const Visual = preload("res://src/media/image_visual.gd")
const Locator = preload("res://src/storage/python_client_locator.gd")
const AccountScope = preload("res://src/domain/account_scope.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const AtomicFile = preload("res://src/storage/atomic_file.gd")
const Schema = preload("res://src/logging/log_schema.gd")
const Events = preload("res://src/logging/log_events.gd")
const Pruner = preload("res://src/storage/cache_pruner.gd")
const MAX_SCOPE_BYTES := 256 * 1024 * 1024
var _download_factory := Callable()
var _root: String
var _max_scope_bytes := MAX_SCOPE_BYTES
var _logger: RefCounted
var _session: Dictionary = {}
var _directory := ""
var _generation := 0
var _states: Dictionary = {}
var _active: Dictionary = {}
var _queue: Array[String] = []
var _recent: Array[String] = []
var _volatile: Dictionary = {}
var _local_source := Callable()
func _init(root: String,logger: RefCounted, download_factory: Callable = Callable()) -> void:
	_download_factory = download_factory
	_root = root
	_logger = logger
## Python 媒体目录由装配层注入；未选择或目录失效时返回空串即可。
func set_local_source(provider: Callable) -> void:
	_local_source = provider
func get_directory() -> String:
	return _directory

func set_max_scope_bytes(limit_bytes: int) -> void:
	_max_scope_bytes = maxi(0, limit_bytes)
	_prune_scope_bytes()

func get_max_scope_bytes() -> int:
	return _max_scope_bytes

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
	session["message_token"] = session.token
	start(session)
func get_generation() -> int:
	return _generation
## 图片的 pin 用同名 .pin 标记文件持久化；不新增数据库 schema。
func pin(id: String) -> Error:
	if id.is_empty() or _directory.is_empty():
		return ERR_UNCONFIGURED
	if not FileAccess.file_exists(_path(id)):
		return ERR_FILE_NOT_FOUND
	return AtomicFile.write_bytes(_pin_path(id), "1".to_utf8_buffer())
func unpin(id: String) -> Error:
	if id.is_empty() or _directory.is_empty():
		return ERR_UNCONFIGURED
	var path := _pin_path(id)
	if not FileAccess.file_exists(path):
		return OK
	return DirAccess.remove_absolute(path)
func is_pinned(id: String) -> bool:
	return not _directory.is_empty() and FileAccess.file_exists(_pin_path(id))
## 容量淘汰可供测试显式触发；pin 与使用中的图片不会被清理。
func prune_scope_bytes(max_bytes: int = -1) -> void:
	_prune_scope_bytes(max_bytes)
## 批量导入后让已加载的气泡重新问一次磁盘；无状态的条目会直接命中新缓存。
func refresh(ids: Array) -> void:
	for value in ids:
		var id := str(value)
		if id.is_empty():
			continue
		_states.erase(id)
		_volatile.erase(id)
		ensure(id)
func start(session: Dictionary) -> void:
	stop()
	var server := ServerAddress.normalize(str(session.get("server","")))
	if server.is_empty() or not session.get("username") is String or not session.get("message_token") is String or session.username.is_empty() or session.message_token.is_empty():
		return
	if not ServerAddress.allows_insecure(server):
		return
	_session = {"server":server,"username":session.username,"token":session.message_token}
	_directory = _root.path_join(AccountScope.compute_key(server, session.username))
	_prune_scope_bytes()
func stop() -> void:
	_generation += 1
	for http in _active.values():
		http.cancel()
		http.queue_free()
	_active.clear()
	_queue.clear()
	_states.clear()
	_recent.clear()
	_volatile.clear()
	_session.clear()
	_directory = ""
func get_state(id: String) -> Dictionary:
	return _states.get(id,{"status":"idle","texture":null,"original_size":Vector2i.ZERO,"code":""}).duplicate()
func store_local(id: String, bytes: PackedByteArray) -> Error:
	if id.is_empty() or _session.is_empty(): return ERR_UNCONFIGURED
	var image := _decode(bytes)
	if image == null: return ERR_INVALID_DATA
	var result := _save(id, bytes)
	if result != OK: _volatile[id] = image
	_ready_image(id, image, "" if result == OK else "CACHE_WRITE_FAILED")
	return result
func ensure(id: String) -> void:
	if id.is_empty() or _session.is_empty() or _states.has(id):
		return
	var cached := _cached(id)
	if cached != null:
		_ready_image(id,cached,"")
		return
	var imported := _local_source_bytes(id)
	if not imported.is_empty():
		var local := _decode(imported)
		if local != null:
			var result := _save(id,imported)
			_ready_image(id,local,"" if result == OK else "CACHE_WRITE_FAILED")
			return
	_states[id] = {"status":"loading","texture":null,"original_size":Vector2i.ZERO,"code":""}
	changed.emit(id,get_state(id))
	_queue.append(id)
	_pump()
## 本地发送的图片只有本地副本，缺失即不可用，不回源服务器。
func ensure_local(id: String) -> void:
	if id.is_empty() or _session.is_empty() or _states.has(id):
		return
	var cached := _cached(id)
	if cached == null:
		_error(id,"IMAGE_MISSING")
		return
	_ready_image(id,cached,"")
func _cached(id: String) -> Image:
	if _directory.is_empty():
		return null
	var path := _path(id)
	if not FileAccess.file_exists(path):
		return null
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return null
	if file.get_length() > Codec.MAX_BYTES:
		file.close()
		DirAccess.remove_absolute(path)
		return null
	var bytes := file.get_buffer(file.get_length())
	file.close()
	var image := _decode(bytes)
	if image == null:
		DirAccess.remove_absolute(path)
	return image
func retry(id: String) -> void:
	if get_state(id).status == "error":
		_states.erase(id)
		ensure(id)
func preview(id: String) -> Texture2D:
	var image: Image = _volatile.get(id)
	if image == null:
		image = _cached(id)
	if image == null:
		_error(id,"INVALID_IMAGE")
		return null
	return ImageTexture.create_from_image(image)


## The image window needs the original bytes to animate GIF frames; bubbles keep
## using the cheap static preview above.
func preview_visual(id: String) -> Variant:
	var bytes := _cached_bytes(id)
	if not bytes.is_empty() and _detect_mime(bytes) == "image/gif":
		var visual = Visual.from_bytes(bytes, "image/gif")
		if visual != null:
			return visual
	return preview(id)


func _cached_bytes(id: String) -> PackedByteArray:
	if _directory.is_empty():
		return PackedByteArray()
	var path := _path(id)
	if not FileAccess.file_exists(path):
		return PackedByteArray()
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null or file.get_length() > Codec.MAX_BYTES:
		return PackedByteArray()
	var bytes := file.get_buffer(file.get_length())
	file.close()
	return bytes


static func _detect_mime(bytes: PackedByteArray) -> String:
	if bytes.size() < 6:
		return ""
	var signature := bytes.slice(0,6).get_string_from_ascii()
	if signature in ["GIF87a", "GIF89a"]:
		return "image/gif"
	if bytes.size() >= 2 and bytes[0] == 0xff and bytes[1] == 0xd8:
		return "image/jpeg"
	if bytes.size() >= 8 and bytes.slice(0,8).hex_encode() == "89504e470d0a1a0a":
		return "image/png"
	if bytes.size() >= 2 and bytes.slice(0,2).get_string_from_ascii() == "BM":
		return "image/bmp"
	if bytes.size() >= 12 and bytes.slice(0,4).get_string_from_ascii() == "RIFF":
		return "image/webp"
	return ""
func _pump() -> void:
	while _active.size() < 3 and not _queue.is_empty():
		var id: String = _queue.pop_front()
		if not _download_factory.is_valid():
			_error(id, "NETWORK_ERROR", "image downloader is not configured")
			continue
		_download(id)

func _download(id: String) -> void:
	var api: Node = _download_factory.call()
	var generation := _generation
	_active[id] = api
	add_child(api)
	var response: Dictionary = await api.download_image(_session, id)
	if generation != _generation:
		return
	_active.erase(id)
	api.queue_free()
	if response.ok:
		_decode_fetched(id, response.data.bytes, str(response.get("trace_id", "")))
	else:
		_error(id, str(response.code), str(response.get("detail", "")))
	_pump()

func _decode_fetched(id: String, body: PackedByteArray, trace_id: String) -> void:
	var decode_started := Time.get_ticks_usec()
	var image := _decode(body)
	_log_performance("decode", Time.get_ticks_usec() - decode_started, body.size(),
		"success" if image != null else "failure", trace_id)
	if image == null:
		_error(id, "INVALID_IMAGE", "image payload could not be decoded")
		return
	var saved := _save(id, body)
	if saved != OK:
		_volatile[id] = image
	_ready_image(id, image, "" if saved == OK else "CACHE_WRITE_FAILED")
func _ready_image(id: String,image: Image,code: String) -> void:
	var thumb: Image = image.duplicate()
	var scale := minf(1.0,480.0/maxi(image.get_width(),image.get_height()))
	if scale<1:
		thumb.resize(maxi(1,int(image.get_width()*scale)),maxi(1,int(image.get_height()*scale)))
	_states[id] = {"status":"ready","texture":ImageTexture.create_from_image(thumb),"original_size":image.get_size(),"code":code}
	_recent.erase(id)
	_recent.append(id)
	while _recent.size()>24:
		var old: String = _recent.pop_front()
		_states.erase(old)
		_volatile.erase(old)
	changed.emit(id,get_state(id))
	_logger.record_as("storage", "storage_history_image_ready", {"scope":"file", "operation":"image_fetch",
		"outcome":"success" if code.is_empty() else "failure", "duration_ms":0,
		"reply_id":id, "code":"OK" if code.is_empty() else code, "phase":"complete"})

func _error(id: String,code: String,detail: String = "") -> void:
	_states[id] = {"status":"error","texture":null,"original_size":Vector2i.ZERO,"code":code}
	changed.emit(id,get_state(id))
	_logger.record_as("storage", "storage_history_image_failed", {"scope":"file", "operation":"image_fetch",
		"outcome":"failure", "duration_ms":0, "reply_id":id, "code":code, "detail":detail,
		"phase":"error", "level":"ERROR"})
func _save(id: String,bytes: PackedByteArray) -> Error:
	var started := Time.get_ticks_usec()
	var transaction_id := Schema.new_transaction_id()
	var error := DirAccess.make_dir_recursive_absolute(_directory)
	if error != OK:
		_log_transaction(transaction_id, "history_image_save", false, started, error)
		return error
	var path := _path(id)
	error = AtomicFile.write_bytes(path, bytes)
	_log_transaction(transaction_id, "history_image_save", error == OK, started, error)
	if error == OK:
		_prune_scope_bytes()
	return error
func _log_performance(operation: String, duration_us: int, bytes: int, outcome: String, trace_id: String) -> void:
	_logger.record_as("storage", "storage_image_operation", {"scope":"file", "operation":operation,
		"outcome":outcome, "duration_ms":int(duration_us / 1000), "bytes":bytes,
		"code":"OK" if outcome == "success" else "INVALID_IMAGE", "phase":"complete"})
func _log_transaction(transaction_id: String, operation: String, success: bool, started: int, error: int) -> void:
	Events.file_transaction(_logger, "history", operation, transaction_id, success, started,
		"OK" if success else "CACHE_WRITE_FAILED", {"detail":"" if success else error_string(error)})
func _path(id: String) -> String:
	return _directory.path_join(id.sha256_text()+".image")
func _pin_path(id: String) -> String:
	return _directory.path_join(id.sha256_text()+".pin")


## 按文件修改时间淘汰旧图片；不读取图片内容，也不影响当前内存纹理。
func _prune_scope_bytes(max_bytes: int = -1) -> void:
	if _directory.is_empty():
		return
	Pruner.prune(
		_directory,
		func(name): return name.ends_with(".image") and not FileAccess.file_exists(
			_directory.path_join(name.trim_suffix(".image") + ".pin")),
		func(item):
			DirAccess.remove_absolute(str(item.path).get_basename() + ".pin")
			return DirAccess.remove_absolute(str(item.path)),
		_max_scope_bytes if max_bytes < 0 else max_bytes,
	)
func _decode(bytes: PackedByteArray) -> Image:
	return Codec.decode(bytes)
func _local_source_bytes(id: String) -> PackedByteArray:
	if not _local_source.is_valid():
		return PackedByteArray()
	var directory := str(_local_source.call())
	if directory.is_empty() or directory == _directory:
		return PackedByteArray()
	var path := Locator.find_image(directory,id)
	if path.is_empty():
		return PackedByteArray()
	var file := FileAccess.open(path,FileAccess.READ)
	if file == null or file.get_length() > Codec.MAX_BYTES:
		if file != null:
			file.close()
		return PackedByteArray()
	var bytes := file.get_buffer(file.get_length())
	file.close()
	return bytes
func _exit_tree() -> void:
	stop()
