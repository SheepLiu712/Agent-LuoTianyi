extends RefCounted
## 每个账号作用域保存双方头像、同步凭据与离线待办。
## 图片、版本和待办独立于 Windows 加密凭据存储。

const AtomicFileWriter = preload("res://src/storage/atomic_file_writer.gd")
const TokenStore = preload("res://src/storage/login_token_store.gd")
const Attachment = preload("res://src/media/image_attachment.gd")
const AvatarImageFraming = preload("res://src/media/avatar_image_framing.gd")
const AccountScope = preload("res://src/domain/account_scope.gd")
const ClientLog = preload("res://src/logging/client_log.gd")

const ALLOWED_MIME: Array[String] = [
	"image/png", "image/jpeg", "image/webp",
]
const SIDES: Array[String] = ["user", "agent"]
const USER_FILE := "user.png"
const AGENT_FILE := "agent.png"
const STATE_FILE := "avatar-state.json"
const FULL_FRAME_ZOOM := 1.0

var _tokens: TokenStore
var _server := ""
var _subject := ""
var _root := ""
var _directory := ""
var _logger: ClientLog
var _state: Dictionary = {}


func _init(root: String, logger: ClientLog, tokens: TokenStore = null) -> void:
	_tokens = tokens
	_root = root
	_logger = logger


func set_scope(server: String, user_id: String) -> void:
	_server = server
	_subject = "avatar/" + user_id if not user_id.is_empty() else ""
	var scope := AccountScope.compute_key(server, user_id)
	_directory = _root.path_join(scope) if not scope.is_empty() else ""
	_state = {} if _directory.is_empty() else _read_state()


func has_avatar(side: String = "user") -> bool:
	var target := _side_path(side)
	return not target.is_empty() and FileAccess.file_exists(target)


func load_texture(side: String = "user") -> Texture2D:
	if not has_avatar(side):
		return null
	var image := Image.load_from_file(
		ProjectSettings.globalize_path(_side_path(side))
	)
	if image == null:
		return null
	return ImageTexture.create_from_image(image)


## 选图对话框只给路径，读盘留在这里，界面层因此不必碰文件系统。
func read_bytes(path: String) -> PackedByteArray:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return PackedByteArray()
	var bytes := file.get_buffer(file.get_length())
	file.close()
	return bytes


func read_image(path: String) -> Image:
	var image := Image.load_from_file(path)
	return image if image != null and not image.is_empty() else null


func prepare_image_side(side: String, image: Image) -> Dictionary:
	if side not in SIDES:
		return _failure("INVALID_INPUT", "unknown avatar side")
	if _directory.is_empty():
		return _failure("NO_ACCOUNT", "no active account scope")
	var squared := AvatarImageFraming.crop(
		image, Vector2.ZERO, FULL_FRAME_ZOOM
	)
	if squared == null:
		return _failure("IMAGE_FORMAT", "image is unavailable")
	var png := squared.save_png_to_buffer()
	return {
		"ok": true,
		"code": "OK",
		"texture": ImageTexture.create_from_image(squared),
		"bytes": png,
	}


func save_side(side: String, bytes: PackedByteArray) -> Dictionary:
	var prepared := prepare_side(side, bytes)
	if not prepared.ok:
		return prepared
	var error := _write_side(side, prepared.bytes)
	return prepared if error == OK else _failure("AVATAR_WRITE_FAILED", error_string(error))


func prepare_side(side: String, bytes: PackedByteArray) -> Dictionary:
	if side not in SIDES:
		return _failure("INVALID_INPUT", "unknown avatar side")
	if _directory.is_empty():
		return _failure("NO_ACCOUNT", "no active account scope")
	if bytes.size() > Attachment.MAX_BYTES:
		return _failure(
			"IMAGE_TOO_LARGE",
			"image exceeds %d bytes" % Attachment.MAX_BYTES,
		)
	# 先按魔数过滤格式，再解码：不支持的格式根本不该走进解码器。
	if Attachment.detect_mime(bytes) not in ALLOWED_MIME:
		return _failure("IMAGE_FORMAT", "unsupported image format")
	var attachment := Attachment.decode_bytes(bytes, "")
	if not bool(attachment.get("ok", false)):
		return _failure(
			str(attachment.get("code", "INVALID_IMAGE")),
			str(attachment.get("detail", "image validation failed")),
		)
	var texture: Texture2D = attachment.get("texture")
	if texture == null:
		return _failure("IMAGE_FORMAT", "decoded image is unavailable")
	var source: Image = texture.get_image()
	if source == null:
		return _failure("IMAGE_FORMAT", "decoded image is unavailable")
	var squared := AvatarImageFraming.fit_square(source)
	var png := squared.save_png_to_buffer()
	return {
		"ok": true,
		"code": "OK",
		"texture": ImageTexture.create_from_image(squared),
		"bytes": png,
	}


func clear_side(side: String) -> Error:
	if side not in SIDES:
		return OK
	if not has_avatar(side):
		return OK
	var error := DirAccess.remove_absolute(
		ProjectSettings.globalize_path(_side_path(side))
	)
	if error != OK and _logger != null:
		_logger.record_as("storage", "storage_avatar_clear_failed", {
			"scope": "file",
			"operation": "avatar_clear",
			"outcome": "failure",
			"duration_ms": 0,
			"code": "AVATAR_WRITE_FAILED",
			"detail": error_string(error),
			"phase": "error",
			"level": "ERROR",
		})
	return error


func get_revision() -> String:
	return str(_state.get("revision", ""))


func set_revision(value: String) -> Error:
	if get_revision() == value:
		return OK
	return _persist_state(_state.merged({"revision": value}, true))


func get_sync_token() -> String:
	if _tokens == null or _directory.is_empty():
		return ""
	return str(_tokens.read(_server, _subject).token)


func set_sync_token(value: String) -> Error:
	if _tokens == null or _directory.is_empty():
		return ERR_UNCONFIGURED
	return _tokens.save(_server, _subject, value) if not value.is_empty() else clear_sync_token()


func clear_sync_token() -> Error:
	if _tokens == null or _directory.is_empty():
		return ERR_UNCONFIGURED
	return _tokens.forget(_server, _subject)


func has_pending(side: String) -> bool:
	var pending: Dictionary = _state.get("pending", {})
	return pending.has(side)


func first_pending_side() -> String:
	var sides := _pending_sides()
	return str(sides[0]) if not sides.is_empty() else ""


## 返回 String 或 null；调用方先用 has_pending 区分「没有待办」与「待上传 null」。
func pending_image(side: String) -> Variant:
	var entry := _read_pending(side)
	return entry.get("image") if entry.has("image") else null


## 图片与待办一起生效。未发布的编辑不应在回到前台时上传。
func commit_edit(side: String, png: PackedByteArray, payload: Variant, updated_at: int) -> Error:
	if side not in SIDES or (payload == null) != png.is_empty():
		return ERR_INVALID_PARAMETER
	var next := _state.duplicate(true)
	next.pending[side] = {"image": payload, "updated_at": updated_at}
	next.revision = ""
	return _commit({side: png}, next)


## 只有所有文件均落盘，才同时确认上传并更新快照版本。
func commit_snapshot(files: Dictionary, uploaded: String, revision: String) -> Error:
	var next := _state.duplicate(true)
	next.pending.erase(uploaded)
	next.revision = revision if next.pending.is_empty() else ""
	return _commit(files, next)


# 两张图片均有大小上限。写入前保留原字节，后续文件或状态替换失败时恢复已改动的一侧。
func _commit(files: Dictionary, next: Dictionary) -> Error:
	var previous := {}
	for side: String in files:
		var original := read_bytes(_side_path(side)) if has_avatar(side) else PackedByteArray()
		if original.is_empty() and has_avatar(side):
			_restore(previous)
			_log_state_failure("cannot read current avatar", "avatar_save", _side_path(side))
			return ERR_FILE_CANT_READ
		if original == files[side]:
			continue
		var error := _replace(side, files[side])
		if error != OK:
			_restore(previous)
			return error
		previous[side] = original
	var result := _persist_state(next)
	if result != OK:
		_restore(previous)
	return result


func _replace(side: String, bytes: PackedByteArray) -> Error:
	if bytes.is_empty():
		return clear_side(side)
	var error := _write_side(side, bytes)
	if error != OK:
		_log_state_failure(error_string(error), "avatar_save", _side_path(side))
	return error


func _restore(previous: Dictionary) -> void:
	for side: String in previous:
		if _replace(side, previous[side]) != OK:
			push_error("无法恢复头像文件：" + side)


func _pending_sides() -> Array[String]:
	var result: Array[String] = []
	var pending: Dictionary = _state.get("pending", {})
	for side in SIDES:
		if pending.has(side):
			result.append(side)
	return result


func _read_pending(side: String) -> Dictionary:
	var pending: Dictionary = _state.get("pending", {})
	if not pending.has(side) or not pending[side] is Dictionary:
		return {}
	return (pending[side] as Dictionary).duplicate(true)


func _default_state() -> Dictionary:
	return {"revision": "", "pending": {}}


func _read_state() -> Dictionary:
	var result := _default_state()
	var data := _read_json(_state_path())
	if data.is_empty():
		return result
	var revision: Variant = data.get("revision")
	if revision is String:
		result["revision"] = str(revision)
	# 丢弃历史明文，由当前登录会话重新取得凭据，绝不将明文作为认证来源。
	if data.has("sync_token"):
		data.erase("sync_token")
		if _write_json(_state_path(), data, "avatar_state") != OK:
			push_error("未能移除头像状态文件中的旧凭据。")
	var pending: Dictionary = {}
	var stored_pending: Variant = data.get("pending")
	if stored_pending is Dictionary:
		for side in SIDES:
			var entry: Variant = stored_pending.get(side)
			if not entry is Dictionary or not entry.has("image"):
				continue
			var image: Variant = entry.get("image")
			if image != null and not image is String:
				continue
			pending[side] = {
				"image": image,
				"updated_at": int(entry.get("updated_at", 0)),
			}
	result["pending"] = pending
	return result


func _read_json(target: String) -> Dictionary:
	if target.is_empty() or not FileAccess.file_exists(target):
		return {}
	var file := FileAccess.open(target, FileAccess.READ)
	if file == null:
		return {}
	var text := file.get_as_text()
	file.close()
	var parser := JSON.new()
	if parser.parse(text) != OK or not parser.data is Dictionary:
		return {}
	return parser.data


func _persist_state(next: Dictionary) -> Error:
	var error := _write_json(_state_path(), next, "avatar_state")
	if error == OK:
		_state = next
	return error


func _write_json(
	target: String, data: Dictionary, operation: String
) -> Error:
	if target.is_empty():
		return ERR_UNCONFIGURED
	var result := AtomicFileWriter.write_text(target, JSON.stringify(data))
	if result != OK:
		_log_state_failure(error_string(result), operation, target)
	return result


func _log_state_failure(
	detail: String, operation: String, target: String = ""
) -> void:
	if _logger == null:
		return
	_logger.record_as("storage", "storage_avatar_save_failed", {
		"scope": "file",
		"operation": operation,
		"target": target,
		"outcome": "failure",
		"duration_ms": 0,
		"code": "AVATAR_WRITE_FAILED",
		"detail": detail,
		"phase": "error",
		"level": "ERROR",
	})


func _side_path(side: String) -> String:
	if _directory.is_empty():
		return ""
	return _directory.path_join(AGENT_FILE if side == "agent" else USER_FILE)


func _state_path() -> String:
	return "" if _directory.is_empty() else _directory.path_join(STATE_FILE)


func _write_side(side: String, bytes: PackedByteArray) -> Error:
	if bytes.is_empty():
		return ERR_INVALID_DATA
	return AtomicFileWriter.write_bytes(_side_path(side), bytes)


func _failure(code: String, detail: String = "") -> Dictionary:
	if _logger != null:
		_logger.record_as("storage", "storage_avatar_save_failed", {
			"scope": "file",
			"operation": "avatar_save",
			"outcome": "failure",
			"duration_ms": 0,
			"code": code,
			"detail": detail,
			"phase": "error",
			"level": "ERROR",
		})
	return {"ok": false, "code": code, "detail": detail, "texture": null}
