extends Node
## 头像的账号态：本地立即生效，远端同步在后台跑。
## 存储与 HTTP 都由装配层注入，所以这里不碰文件系统，也不依赖具体请求实现。
signal avatar_changed(side: String, texture: Texture2D)
## 服务端拒收某一侧的头像（422）：待上传记录已清除，不再重试。
signal upload_rejected(side: String)
const Defaults = preload("res://src/network/network_defaults.gd")
const AvatarStore = preload("res://src/storage/avatar_store.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const ModuleLogger = preload("res://src/logging/module_logger.gd")
const SIDE_USER := "user"
const SIDE_AGENT := "agent"
const MS_PER_SECOND := 1000.0
const Attachment = preload("res://src/media/image_attachment.gd")
const AvatarApi = preload("res://src/network/avatar_api.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const SIDES: Array[String] = [SIDE_USER, SIDE_AGENT]
const FOREGROUND_INTERVAL_MS := 5 * 60 * 1000
const CODE_AVATAR_WRITE_FAILED := "AVATAR_WRITE_FAILED"
const CODE_IMAGE_FORMAT := "IMAGE_FORMAT"
const CODE_IMAGE_READ_FAILED := "IMAGE_READ_FAILED"
const CODE_IMAGE_TOO_LARGE := "IMAGE_TOO_LARGE"
const CODE_INVALID_IMAGE := "INVALID_IMAGE"
const CODE_INVALID_INPUT := "INVALID_INPUT"
const CODE_NO_ACCOUNT := "NO_ACCOUNT"
const CODE_OK := "OK"
const CODE_STORAGE_ERROR := "STORAGE_ERROR"

var _user_texture: Texture2D
var _agent_texture: Texture2D
var _clock: Callable = Callable()
var _retry_delays_ms: Array[int] = Defaults.AVATAR_RETRY_DELAYS_MS.duplicate()
var _retry_timer: Timer
var _store: AvatarStore
var _logger: ClientLog
var _api: AvatarApi
var _session: Dictionary = {}
var _server := ""
var _username := ""
var _message_token := ""
var _sync_token := ""
var _revision := ""
var _is_active := false
var _is_foreground := true
var _generation := 0
var _is_requesting := false
var _request_generation := -1
var _retry_index := 0
var _last_success_ms := -1


func _init(
	store: AvatarStore,
	logger: ClientLog,
	api: AvatarApi = null,
	clock_source: Callable = Callable(),
	retry_delays: Array[int] = Defaults.AVATAR_RETRY_DELAYS_MS
) -> void:
	_clock = clock_source
	_retry_delays_ms.assign(retry_delays)
	_store = store
	_logger = logger
	_api = api if api != null else AvatarApi.new(Defaults.DEFAULT_HTTP_TIMEOUT_SECONDS, logger)
	if _api.get_parent() == null:
		add_child(_api)


func _ready() -> void:
	_retry_timer = Timer.new()
	_retry_timer.one_shot = true
	_retry_timer.timeout.connect(_on_retry_timeout)
	add_child(_retry_timer)
	var window := get_window()
	if window == null:
		return
	if not window.focus_entered.is_connected(_on_window_focus_entered):
		window.focus_entered.connect(_on_window_focus_entered)
	if not window.focus_exited.is_connected(_on_window_focus_exited):
		window.focus_exited.connect(_on_window_focus_exited)


func _exit_tree() -> void:
	_generation += 1
	_is_active = false
	if _api != null:
		_api.cancel()
	if _retry_timer != null:
		_retry_timer.stop()


static func _failure(code: String, detail: String = "") -> Dictionary:
	return {"ok": false, "code": code, "detail": detail}


func start(session: Dictionary) -> void:
	_generation += 1
	if _api != null:
		_api.cancel()
	_is_requesting = false
	_retry_index = 0
	if _retry_timer != null:
		_retry_timer.stop()
	_session = session.duplicate(true)
	_server = ServerAddress.normalize(str(session.get("server", "")))
	_username = str(session.get("username", ""))
	_message_token = str(session.get("message_token", ""))
	_is_active = not _server.is_empty() and not _username.is_empty()
	_store.set_scope(_server, _username)
	_sync_token = _store.get_sync_token()
	_revision = _store.get_revision()
	_last_success_ms = -1
	_set_side_texture(SIDE_USER, _store.load_texture(SIDE_USER), true)
	_set_side_texture(SIDE_AGENT, _store.load_texture(SIDE_AGENT), true)
	_sync_next_async.call_deferred()


func stop() -> void:
	_generation += 1
	_is_active = false
	_is_requesting = false
	_retry_index = 0
	if _retry_timer != null:
		_retry_timer.stop()
	if _api != null:
		_api.cancel()
	_session.clear()
	_server = ""
	_username = ""
	_message_token = ""
	_sync_token = ""
	_revision = ""
	_last_success_ms = -1
	_store.set_scope("", "")
	_set_side_texture(SIDE_USER, null, true)
	_set_side_texture(SIDE_AGENT, null, true)


func get_texture(side: String = SIDE_USER) -> Texture2D:
	return _agent_texture if side == SIDE_AGENT else _user_texture


func get_username() -> String:
	return _username


func has_custom(side: String = SIDE_USER) -> bool:
	return get_texture(side) != null


## 打开头像编辑页或用户手动重试时调用：显式检查会重置有限重试预算。
func refresh() -> void:
	if not _is_active:
		return
	_retry_index = 0
	if _retry_timer != null:
		_retry_timer.stop()
	_sync_next_async()


func set_foreground(is_foreground: bool) -> void:
	if _is_foreground == is_foreground:
		return
	_is_foreground = is_foreground
	if not is_foreground:
		if _retry_timer != null:
			_retry_timer.stop()
		return
	if not _is_active:
		return
	# 待上传修改不受五分钟门槛限制；纯拉取按上次成功时间节流。
	if not _store.first_pending_side().is_empty():
		_sync_next_async()
		return
	var now := _now_ms()
	if _last_success_ms < 0 or now - _last_success_ms >= FOREGROUND_INTERVAL_MS:
		_sync_next_async()


func apply_bytes(bytes: PackedByteArray, side: String = SIDE_USER) -> Dictionary:
	if not _is_active:
		return _failure(CODE_NO_ACCOUNT, "no active account scope")
	if side not in SIDES:
		return _failure(CODE_INVALID_INPUT, "unknown avatar side")
	return _commit_local(side, _store.save_side(side, bytes))


## 头像页拿到的是路径而不是字节：读盘交给存储，这里只做结果归一。
func apply_file(path: String, side: String = SIDE_USER) -> Dictionary:
	var bytes: PackedByteArray = _store.read_bytes(path)
	if bytes.is_empty():
		_log_read_failure()
		return _failure(CODE_IMAGE_READ_FAILED, "selected image file could not be read")
	return apply_bytes(bytes, side)


func read_image(path: String) -> Image:
	return _store.read_image(path)


func open_image(path: String) -> Dictionary:
	var bytes: PackedByteArray = _store.read_bytes(path)
	if bytes.is_empty():
		return {"ok": false, "code": CODE_IMAGE_READ_FAILED}
	var mime := Attachment.detect_mime(bytes)
	if mime not in AvatarStore.ALLOWED_MIME:
		return {"ok": false, "code": CODE_IMAGE_FORMAT}
	var image: Image = _store.read_image(path)
	return (
		{"ok": true, "code": CODE_OK, "image": image}
		if image != null
		else {"ok": false, "code": CODE_IMAGE_READ_FAILED}
	)


## 保存裁剪后的图片；side 明确指定双方头像中的一侧。
func apply_image(image: Image, side: String = SIDE_USER) -> Dictionary:
	if not _is_active:
		return _failure(CODE_NO_ACCOUNT, "no active account scope")
	if side not in SIDES:
		return _failure(CODE_INVALID_INPUT, "unknown avatar side")
	if image == null:
		return _failure(CODE_IMAGE_FORMAT, "image is unavailable")
	return _commit_local(side, _store.save_image_side(side, image))


func reset(side: String = SIDE_USER) -> Dictionary:
	if not _is_active:
		return _failure(CODE_NO_ACCOUNT, "no active account scope")
	if side not in SIDES:
		return _failure(CODE_INVALID_INPUT, "unknown avatar side")
	var error: Error = _store.clear_side(side)
	if error != OK:
		return _failure(CODE_AVATAR_WRITE_FAILED, error_string(error))
	_set_side_texture(side, null, true)
	_generation += 1
	_store.write_pending(side, null, _now_ms())
	_retry_index = 0
	if _retry_timer != null:
		_retry_timer.stop()
	_sync_next_async.call_deferred()
	return {"ok": true, "code": CODE_OK, "detail": ""}


func _commit_local(side: String, result: Dictionary) -> Dictionary:
	if not result.get("ok", false):
		return {
			"ok": false,
			"code": str(result.get("code", CODE_AVATAR_WRITE_FAILED)),
			"detail": str(result.get("detail", ""))
		}
	var bytes: PackedByteArray = result.get("bytes", PackedByteArray())
	_set_side_texture(side, result.get("texture") as Texture2D, true)
	_generation += 1
	_store.write_pending(side, AvatarApi.encode_image(bytes), _now_ms())
	_retry_index = 0
	if _retry_timer != null:
		_retry_timer.stop()
	_log_success()
	_sync_next_async.call_deferred()
	return {"ok": true, "code": CODE_OK, "detail": ""}


# 一次只发一个请求：PUT 优先处理待办，没有待办才 GET。
# 每次本地修改都会递增 generation，旧请求回来时连快照都不许落盘。
func _sync_next_async() -> void:
	if not _can_sync():
		return
	var pending_side: String = _store.first_pending_side()
	_is_requesting = true
	var generation := _generation
	_request_generation = generation
	var response: Dictionary = await _send_sync_request_async(pending_side)
	if not is_inside_tree():
		return
	if _request_generation == generation:
		_is_requesting = false
	if generation != _generation or not _is_active:
		if _is_active:
			_sync_next_async.call_deferred()
		return
	_apply_sync_response(pending_side, response)


func _can_sync() -> bool:
	return (
		_is_active
		and _is_foreground
		and not _is_requesting
		and not _username.is_empty()
		and not _message_token.is_empty()
		and is_inside_tree()
	)


func _send_sync_request_async(pending_side: String) -> Dictionary:
	if not pending_side.is_empty():
		var image: Variant = _store.pending_image(pending_side)
		if image is String:
			return await _api.put_image_async(_session, pending_side, str(image), _sync_token)
		return await _api.clear_image_async(_session, pending_side, _sync_token)
	return await _api.fetch_async(_session, _revision, _sync_token)


func _apply_sync_response(pending_side: String, response: Dictionary) -> void:
	if bool(response.get("clear_sync_token", false)):
		_sync_token = ""
		_store.clear_sync_token()
	if not bool(response.get("ok", false)):
		_handle_sync_failure(pending_side, response)
		return
	_last_success_ms = _now_ms()
	_retry_index = 0
	if _retry_timer != null:
		_retry_timer.stop()
	if bool(response.get("not_modified", false)):
		_adopt_sync_token(response)
		return
	if not pending_side.is_empty():
		# clear_pending 内部经 _persist_state 写盘，失败已由 AvatarStore 记录 storage_avatar_save_failed。
		_store.clear_pending(pending_side)
	_apply_snapshot(response)
	_adopt_sync_token(response)
	var revision := str(response.get("revision", ""))
	if not revision.is_empty():
		_revision = revision
		_store.set_revision(revision)
	if not _store.first_pending_side().is_empty():
		_sync_next_async.call_deferred()


# 快照不能覆盖仍在待上传的侧；PUT 刚清掉的那一侧才接受服务端结果。
func _apply_snapshot(response: Dictionary) -> void:
	for side in SIDES:
		if _store.has_pending(side):
			continue
		var value: Variant = response.get(side)
		if value == null:
			var has_changed: bool = _store.has_avatar(side) or get_texture(side) != null
			# clear_side 也把共享的 username 级记录写成已知 null，换服才会继续迁移。
			var clear_side_err: Error = _store.clear_side(side)
			if clear_side_err != OK:
				_log_clear_failure(side, "clear_side", clear_side_err)
			if has_changed:
				_set_side_texture(side, null, true)
			continue
		var bytes := AvatarApi.decode_image(str(value))
		if bytes.is_empty():
			continue
		var saved: Dictionary = _store.save_side(side, bytes)
		if saved.get("ok", false):
			_set_side_texture(side, saved.get("texture") as Texture2D, true)


func _adopt_sync_token(response: Dictionary) -> void:
	var token: Variant = response.get("sync_token", "")
	if token is String and not token.is_empty() and token != _sync_token:
		_sync_token = token
		_store.set_sync_token(token)


func _set_side_texture(side: String, texture: Texture2D, should_notify: bool) -> void:
	if side == SIDE_AGENT:
		_agent_texture = texture
	else:
		_user_texture = texture
	if should_notify:
		avatar_changed.emit(side, texture)


# 服务端以 422 拒收头像（server/src/web/http/user_interface.py put_avatar 把 ValueError 转成 422）：
# 同一张图重试也不会成功，所以清掉待上传记录、写 WARN 并通知头像面板。
# 服务端版本没变，带原 revision 的条件请求只会得到 304，被拒的图片会一直留在本地；
# 所以先丢掉 revision（内存和磁盘都丢，重启后也不会再发条件请求），再不带条件头拉一次完整快照，
# 本地头像回到服务端保存的版本。其他失败按原有限次重试。
func _handle_sync_failure(pending_side: String, response: Dictionary) -> void:
	if pending_side.is_empty() or str(response.get("code", "")) != CODE_INVALID_IMAGE:
		_schedule_retry()
		return
	# clear_pending 内部失败已由 AvatarStore 记录 storage_avatar_save_failed。
	_store.clear_pending(pending_side)
	_revision = ""
	_store.set_revision("")
	_log_upload_rejected(pending_side, str(response.get("detail", "")))
	upload_rejected.emit(pending_side)
	_sync_next_async.call_deferred()


func _schedule_retry() -> void:
	if not _is_active or not _is_foreground:
		return
	# 纯拉取失败不启动定时重试：只有离线待办才值得反复尝试。
	if _store.first_pending_side().is_empty():
		return
	if _retry_index >= _retry_delays_ms.size():
		return
	var delay := maxi(1, int(_retry_delays_ms[_retry_index]))
	_retry_index += 1
	_retry_timer.start(float(delay) / MS_PER_SECOND)


func _on_retry_timeout() -> void:
	_sync_next_async()


func _on_window_focus_entered() -> void:
	set_foreground(true)


func _on_window_focus_exited() -> void:
	set_foreground(false)


func _now_ms() -> int:
	return int(_clock.call()) if _clock.is_valid() else Time.get_ticks_msec()


func _log_success() -> void:
	_logger.record_as("business", "avatar_applied", {"code": CODE_OK, "phase": "complete"})


func _log_upload_rejected(side: String, detail: String) -> void:
	_logger.record_as(
		"business",
		"avatar_applied",
		{
			"code": CODE_INVALID_IMAGE,
			"phase": "failed",
			"outcome": "failure",
			"level": ModuleLogger.LEVEL_WARN,
			"detail": "server rejected the %s avatar upload; pending upload cleared: %s" % [side, detail]
		}
	)


func _log_clear_failure(side: String, action: String, err: Error) -> void:
	_logger.record_as(
		"business",
		"avatar_applied",
		{
			"code": CODE_STORAGE_ERROR,
			"phase": "cleanup",
			"outcome": "failure",
			"level": ModuleLogger.LEVEL_WARN,
			"detail": "avatar %s %s failed: %s" % [side, action, error_string(err)]
		}
	)


# 保存失败已由 AvatarStore 记录一次；这里只补读盘失败，避免重复告警。
func _log_read_failure() -> void:
	_logger.record_as(
		"business",
		"avatar_applied",
		{
			"code": CODE_IMAGE_READ_FAILED,
			"phase": "failed",
			"outcome": "failure",
			"detail": "selected image file could not be read",
			"level": ModuleLogger.LEVEL_ERROR
		}
	)
